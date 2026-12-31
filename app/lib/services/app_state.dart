import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, Platform;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'account_scope.dart';
import 'capture_health.dart';
import 'api_client.dart';
import 'backup_checksum.dart';
import 'backup_models.dart';
import 'chat_c4_service.dart';
import 'chat_delta.dart';
import 'connection_probe.dart';
import 'diagnostics_models.dart';
import 'events_service.dart';
import 'family_chat_queue.dart';
import 'local_db.dart';
import 'location_service.dart';
import 'native_bridge.dart';
import 'operation_trace.dart';
import 'outbox.dart';
import 'shopping_reuse_write.dart';
import 'package_service.dart';
import 'payment_inbox_service.dart';
import 'perm_version_watcher.dart';
import 'reminders.dart';
import 'sync_scheduler.dart';
import 'sync_toggles.dart';
import 'txn_rules_service.dart';
import '../utils/app_version.dart';
import '../utils/bill_import_preview.dart';
import '../utils/duplicate_fingerprint.dart';
import 'music_background_service.dart';
import '../utils/bill_xlsx_parser.dart';
import '../utils/course_time.dart' as ct;
import '../utils/home_prefs.dart';
import '../utils/inbox_organize.dart';
import '../utils/kitchen_insights.dart' show normalizeMinQty;
import '../utils/period.dart';
import '../utils/region.dart';
import '../utils/scene_inference.dart';
import '../utils/solar_terms.dart' as st;
import '../utils/time_format.dart';
import '../utils/trip_scope.dart'
    show
        kTripParticipantConfirmed,
        kTripParticipantOffered,
        kTripParticipantDeclined,
        normalizeTripParticipantStatus,
        tripFlagOn;
import '../utils/reconcile_cards.dart';

// RegionOption 与地区纯函数定义在 utils/region.dart；这里继续对外导出，原有 import 不受影响。
export '../utils/region.dart'
    show RegionOption, regionFromGeo, regionWeatherCity;

const List<RegionOption> kChinaRegions = [
  RegionOption(label: '北京', cityQuery: 'Beijing', province: '北京'),
  RegionOption(label: '上海', cityQuery: 'Shanghai', province: '上海'),
  RegionOption(label: '广州（广东）', cityQuery: 'Guangzhou', province: '广东'),
  RegionOption(label: '深圳（广东）', cityQuery: 'Shenzhen', province: '广东'),
  RegionOption(label: '杭州（浙江）', cityQuery: 'Hangzhou', province: '浙江'),
  RegionOption(label: '南京（江苏）', cityQuery: 'Nanjing', province: '江苏'),
  RegionOption(label: '苏州（江苏）', cityQuery: 'Suzhou', province: '江苏'),
  RegionOption(label: '成都（四川）', cityQuery: 'Chengdu', province: '四川'),
  RegionOption(label: '重庆', cityQuery: 'Chongqing', province: '重庆'),
  RegionOption(label: '武汉（湖北）', cityQuery: 'Wuhan', province: '湖北'),
  RegionOption(label: '长沙（湖南）', cityQuery: 'Changsha', province: '湖南'),
  RegionOption(label: '西安（陕西）', cityQuery: 'Xian', province: '陕西'),
  RegionOption(label: '郑州（河南）', cityQuery: 'Zhengzhou', province: '河南'),
  RegionOption(label: '济南（山东）', cityQuery: 'Jinan', province: '山东'),
  RegionOption(label: '青岛（山东）', cityQuery: 'Qingdao', province: '山东'),
  RegionOption(label: '天津', cityQuery: 'Tianjin', province: '天津'),
  RegionOption(label: '厦门（福建）', cityQuery: 'Xiamen', province: '福建'),
  RegionOption(label: '合肥（安徽）', cityQuery: 'Hefei', province: '安徽'),
  RegionOption(label: '沈阳（辽宁）', cityQuery: 'Shenyang', province: '辽宁'),
  RegionOption(label: '哈尔滨（黑龙江）', cityQuery: 'Harbin', province: '黑龙江'),
  RegionOption(label: '昆明（云南）', cityQuery: 'Kunming', province: '云南'),
  RegionOption(label: '南宁（广西）', cityQuery: 'Nanning', province: '广西'),
  RegionOption(label: '海口（海南）', cityQuery: 'Haikou', province: '海南'),
];

/// v2.0：首页场景自动切换的轻提示（不弹窗；可撤销 / 关闭，持久化后可跨重启撤销）。
class SceneSwitchNotice {
  const SceneSwitchNotice({
    required this.contextKey,
    required this.contextLabel,
    required this.reason,
    required this.fromScene,
    required this.toScene,
  });

  /// 触发切换的情境 key（如 work / study / family）。
  final String contextKey;
  final String contextLabel;
  final String reason;

  /// 切换前的 sceneMode（撤销时恢复原值，保留 elder 等旧值语义）。
  final String fromScene;
  final String toScene;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'contextKey': contextKey,
    'contextLabel': contextLabel,
    'reason': reason,
    'fromScene': fromScene,
    'toScene': toScene,
  };

  static SceneSwitchNotice? fromJsonString(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final contextKey = (decoded['contextKey'] ?? '').toString().trim();
      final contextLabel = (decoded['contextLabel'] ?? '').toString().trim();
      final reason = (decoded['reason'] ?? '').toString().trim();
      final fromScene = (decoded['fromScene'] ?? '').toString().trim();
      final toScene = (decoded['toScene'] ?? '').toString().trim();
      if (contextKey.isEmpty || fromScene.isEmpty || toScene.isEmpty) {
        return null;
      }
      return SceneSwitchNotice(
        contextKey: contextKey,
        contextLabel: contextLabel.isEmpty ? contextKey : contextLabel,
        reason: reason,
        fromScene: fromScene,
        toScene: toScene,
      );
    } catch (_) {
      return null;
    }
  }
}

/// 切换账号/退出登录前的影响预览：本机还有多少待同步数据会留在旧账号分区。
class ConnectionSwitchPreview {
  const ConnectionSwitchPreview({
    required this.outboxPending,
    required this.outboxFailed,
    required this.chatPending,
    required this.chatImages,
    required this.paymentInboxPending,
    required this.sameConfig,
    required this.isLogout,
  });

  /// 发件箱待发送（pending）条数。
  final int outboxPending;

  /// 发件箱发送失败（failed，需手动重试）条数。
  final int outboxFailed;

  /// 家庭聊天待发队列条数（pending / failed / 结果不明等未确认项）。
  final int chatPending;

  /// 其中带本机图片/附件且尚未确认的条数。
  final int chatImages;

  /// 本机待核对支付通知条数（`paymentReviews`，均为待人工处理项）。
  final int paymentInboxPending;

  /// 归一化后地址与 Key 与当前配置完全一致。
  final bool sameConfig;

  /// 同地址、清空 Key（退出登录）。
  final bool isLogout;

  bool get hasPending =>
      outboxPending > 0 ||
      outboxFailed > 0 ||
      chatPending > 0 ||
      chatImages > 0 ||
      paymentInboxPending > 0;

  /// 单行摘要（不含任何密钥/内容）。
  String get summary {
    final parts = <String>[];
    if (outboxPending > 0) parts.add('待发送 $outboxPending 条');
    if (outboxFailed > 0) parts.add('发送失败 $outboxFailed 条');
    if (chatPending > 0) {
      parts.add(
        chatImages > 0
            ? '聊天待发 $chatPending 条（含图片 $chatImages 条）'
            : '聊天待发 $chatPending 条',
      );
    }
    if (paymentInboxPending > 0) parts.add('支付待核对 $paymentInboxPending 条');
    if (parts.isEmpty) return '本机没有待同步数据';
    return parts.join('、');
  }
}

/// 切换账号/退出登录时本机仍有待同步数据、但调用方未确认：不改变任何配置与数据。
class ConnectionSwitchPendingException implements Exception {
  const ConnectionSwitchPendingException(this.preview);

  final ConnectionSwitchPreview preview;

  String get message => preview.summary;

  @override
  String toString() => '切换前有待同步数据：${preview.summary}';
}

/// 批量拉取一轮的结果：`done`（已结算，可含单资源失败）、`fallback`（服务端不支持，
/// 改走 legacy）、`abort`（鉴权/网络/5xx 等，错误已记录，不再扇出 legacy）。
class _BatchSyncOutcome {
  const _BatchSyncOutcome(this.status, {this.briefRes});

  final String status;
  final Map<String, dynamic>? briefRes;
}

/// 一次 messages 键集分页拉取的结果（P0-D §6.1）。
class _ChatDeltaFetch {
  const _ChatDeltaFetch({
    required this.rows,
    required this.legacy,
    required this.maxSeq,
  });

  /// 全部页缓冲后的原始服务端行（含软删除行）。
  final List<Map<String, dynamic>> rows;

  /// 服务端旧协议（非键集）回退，rows 为完整列表。
  final bool legacy;

  /// 所有返回行中的最大 change_seq（无则 null）。
  final int? maxSeq;
}

/// messages 内存合并结果（不改缓存/本地库/游标）。
class _ChatMergeResult {
  const _ChatMergeResult({
    required this.rows,
    required this.changed,
    required this.tombstones,
    this.resolvedIds = const <String>{},
    this.maxSeq,
  });

  final List<Map<String, dynamic>> rows;
  final bool changed;
  final Map<String, Map<String, dynamic>> tombstones;
  final Set<String> resolvedIds;
  final int? maxSeq;
}

class AppState extends ChangeNotifier {
  static const _uuid = Uuid();

  /// v1.7：当前活跃实例（供必须无参可构造的 FamilyChatPage 兜底取用）。
  static AppState? activeInstance;
  AppState() {
    activeInstance = this;
  }

  // --- 家庭聊天 v1.7 本机状态（队列 / 在途 / 置顶在途） ---
  FamilyChatQueue? _chatQueue;
  String _chatQueueScope = '';
  Future<FamilyChatQueue>? _chatQueueLoading;
  final List<String> _localSendOrder = <String>[];
  final Set<String> _chatInFlight = <String>{};
  final Set<String> _chatCancelled = <String>{};
  final Set<String> _pinsInFlight = <String>{};

  String serverUrl = 'http://100.115.133.107:3000';
  String apiKey = '';

  /// v1.9 C4：App 级 SSE 实时事件服务（由 `main.dart` 生命周期持有；页面只读复用，
  /// 不负责销毁）。为 null 时家庭聊天页不显示实时状态，由既有轮询兜底。
  EventsService? eventsService;
  RegionOption region = kChinaRegions.first;

  Map<String, dynamic>? currentMember;
  Map<String, dynamic>? briefing;
  List<Map<String, dynamic>> todos = [];
  List<Map<String, dynamic>> goals = [];
  List<Map<String, dynamic>> inbox = [];
  List<Map<String, dynamic>> transactions = [];

  /// v1.9：本机待核对通知队列（原生 review_queue_json + 本机缓存 `payment_reviews_cache_v1`）。
  List<Map<String, dynamic>> paymentReviews = [];

  /// v1.9：本机待核对通知的原生/网络接口（默认真实实现，测试可注入假实现）。
  /// 延迟初始化：默认实现内部持有 http.Client，不能在每次构造 AppState 时急切创建。
  NativePaymentReviewApi? _paymentReviewApi;
  NativePaymentReviewApi get paymentReviewApi =>
      _paymentReviewApi ??= NativePaymentReviewService.instance;
  set paymentReviewApi(NativePaymentReviewApi value) =>
      _paymentReviewApi = value;

  /// v2.3 B3：同一待核对通知的提交互斥锁（连点/重复调用只执行一次；ack 失败重试期间仍保持）。
  final Set<String> _paymentReviewSubmitLocks = <String>{};

  /// v2.3 B3：正在重试原生 ack 的通知（只重试移除，不再写账）。
  final Set<String> _paymentReviewAckRetrying = <String>{};

  /// v2.3 B1：同步序号（迟到的 loadLocalReviews 响应按序号丢弃）。
  int _paymentReviewSyncSeq = 0;

  /// v2.3 B3：该本机通知是否正在提交/重试移除（界面据此禁用确认/忽略按钮）。
  bool isPaymentReviewBusy(String reviewId) {
    final id = reviewId.trim();
    return _paymentReviewSubmitLocks.contains(id) ||
        _paymentReviewAckRetrying.contains(id);
  }

  /// v2.3 B1：统一待核对面板（唯一数据源：本机通知 + 待确认流水 + 入站事件 + 服务端对账 + 发件箱）。
  /// 首页/待办/侧栏/小组件/核对页都应读取这一个结果。
  ReconcileBoard get reconcileBoard {
    final memberId = currentMember?['id']?.toString();
    // 切人后旧成员的对账快照不再展示（快照所属成员为空时兼容直接注入的场景）。
    final snapshot = reconcileSnapshotForCurrentMember;
    return buildReconcileBoard(
      localReviews: paymentReviews,
      serverResponse: snapshot,
      outboxEntries: outbox.entries,
      pendingTransactions: transactions,
      currentMemberId: memberId,
    );
  }

  /// 当前成员可用的对账快照；快照属于其他成员时返回 null（切号后不回显旧成员数据）。
  Map<String, dynamic>? get reconcileSnapshotForCurrentMember {
    final memberId = currentMember?['id']?.toString() ?? '';
    final snapshotMember = _reconcileSnapshotMemberId.isEmpty
        ? memberId
        : _reconcileSnapshotMemberId;
    if (snapshotMember != memberId) return null;
    // 同一成员但会话代次已变化（例如切走再切回）时，旧快照也不再视为可信缓存。
    if (_reconcileSnapshotSessionGen >= 0 &&
        _reconcileSnapshotSessionGen != _sessionGen) {
      return null;
    }
    return lastReconcileSnapshot;
  }

  /// 当前成员对账快照的同步时间；无有效快照时返回 null。
  DateTime? get reconcileSnapshotAtForCurrentMember =>
      reconcileSnapshotForCurrentMember == null ? null : lastReconcileSnapshotAt;

  /// v2.3 B1：当前成员可操作的待核对卡片（已按 review_id / 流水 ID / 事件 ID 明确关联去重）。
  List<ReconcileCard> get reconcileCards => reconcileBoard.cards;

  /// v2.0：本地拉黑的支付关键词（「这不是账单」→ 后续自动导入命中直接 ack 不入账）。
  List<String> blockedPaymentKeywords = <String>[];
  static const String _kBlockedPaymentKeywords = 'blocked_payment_keywords';

  /// v2.0：记账规则接口（核对即学习；默认真实实现，测试可注入假实现）。
  TxnRulesApi? _txnRulesApi;
  TxnRulesApi get txnRulesApi => _txnRulesApi ??= TxnRulesService.instance;
  set txnRulesApi(TxnRulesApi value) => _txnRulesApi = value;
  List<Map<String, dynamic>> metrics = [];
  List<Map<String, dynamic>> subscriptions = [];
  List<Map<String, dynamic>> certificates = [];
  List<Map<String, dynamic>> trips = [];
  List<Map<String, dynamic>> assets = [];
  List<Map<String, dynamic>> reports = [];
  List<Map<String, dynamic>> messages = [];
  List<Map<String, dynamic>> courses = [];
  List<Map<String, dynamic>> exams = [];
  List<Map<String, dynamic>> budgets = [];
  List<Map<String, dynamic>> familyMembers = [];
  List<Map<String, dynamic>> wishlist = [];
  List<Map<String, dynamic>> events = [];
  List<Map<String, dynamic>> shopping = [];
  List<Map<String, dynamic>> chores = [];
  List<Map<String, dynamic>> grades = [];
  List<Map<String, dynamic>> medications = [];
  List<Map<String, dynamic>> packages = [];

  /// 家庭代取卡（来自 GET /api/pickup-cards 的安全共享视图，随常规同步刷新并缓存）。
  /// 首页聚焦卡、家庭责任区与本机提醒都复用这一份数据，不为每张卡单独发请求。
  List<Map<String, dynamic>> pickupCards = [];
  List<Map<String, dynamic>> pantryItems = [];
  List<Map<String, dynamic>> recipes = [];
  List<Map<String, dynamic>> mealPlans = [];
  List<Map<String, dynamic>> ingredientAliases = [];
  List<Map<String, dynamic>> recurringRules = [];
  List<Map<String, dynamic>> familyPhotos = [];
  List<Map<String, dynamic>> focusSessions = [];
  // ===== v1.7 新增资源（服务端 RESOURCES 同名 path）=====
  List<Map<String, dynamic>> homework = [];
  List<Map<String, dynamic>> shiftTemplates = [];
  List<Map<String, dynamic>> shiftExceptions = [];
  List<Map<String, dynamic>> taskHandoffs = [];
  List<Map<String, dynamic>> tripParticipants = [];
  List<Map<String, dynamic>> tripMemories = [];
  Map<String, dynamic>? latestMonthlyInsight;
  List<String> customBriefingTopics = [];
  List<String> customBriefingUrls = [];
  int briefingNewsCount = 15;
  List<Map<String, dynamic>> quickExpenseTemplates = [
    {'label': '早餐', 'category': '餐饮', 'amount': 12.0},
    {'label': '午餐/外卖', 'category': '餐饮', 'amount': 25.0},
    {'label': '咖啡/奶茶', 'category': '餐饮', 'amount': 18.0},
    {'label': '地铁/打车', 'category': '交通', 'amount': 6.0},
    {'label': '日用超市', 'category': '日用', 'amount': 35.0},
  ];
  Map<String, dynamic>? memberSettings;
  Map<String, dynamic>? adminFamilyTx;

  /// 功能开关：AI 动态/羊毛（默认开启，可在侧边栏一键关闭）
  bool showAiDeals = true;

  /// 功能开关：作息与屏幕时长监测（默认关闭，开启后首页显示并支持手环/系统时长接入）
  bool enableMetricsTracking = false;

  /// 管理员专属开关：整合家庭账单（默认关闭！）
  bool showAdminFamilyLedger = false;

  /// 主题色（默认晴空蓝 blue，告别单一绿色；支持 blue/indigo/amber/rose/slate）
  String themeKey = 'blue';

  /// 深色模式
  bool darkMode = false;

  /// 场景模式：student / work / shift / family / personal
  /// （兼容旧值 standard / elder：比较与切换时归一为 personal，字号由 fontScale 单独保留）
  String sceneMode = 'student';

  /// v2.0：情境自动切换开关（默认开启；关闭后只推断不改 sceneMode）。
  bool sceneAuto = true;

  /// v2.0：用户显式选择的长期角色（'' = 自动推断；student/work/shift/family/personal）。
  String explicitRole = '';

  /// v2.0：自动切换策略（连续两次撤销禁用该情境 / 手动更改清零撤销计数）。
  AutoSwitchPolicy scenePolicy = const AutoSwitchPolicy();

  /// v2.0：情境 key → 用户手动选择的场景预设（学习该情境偏好，持久化）。
  Map<String, String> manualContextScenes = <String, String>{};

  /// v2.0：最近一次自动切换轻提示（首页顶部一行 + 撤销）；由用户撤销/确认后清空。
  SceneSwitchNotice? sceneSwitchNotice;

  RoleInference? _inferredRole;
  ContextInference? _inferredContext;

  /// v2.0：最近一次推断出的长期角色 / 当前情境（供设置页显示，不参与业务写库）。
  RoleInference? get inferredRole => _inferredRole;
  ContextInference? get inferredContext => _inferredContext;

  SharedPreferences? _prefsCache;

  // ===== v2.1 P0-A：账号本地数据分区 / 会话代次（§3.2.3） =====

  /// 当前已验证账号分区键（`归一化入口|实例标识|成员ID`）。
  /// 空字符串表示尚未确认归属（未验证 / 旧服务端），此时账号缓存仍读写旧版全局 key。
  String accountScopeKey = '';

  /// 当前分区在 SharedPreferences 中使用的短 scopeId；未确认归属时为空字符串。
  String get accountScopeId =>
      accountScopeKey.isEmpty ? '' : AccountScope.scopeIdOf(accountScopeKey);

  /// 语义同 [accountScopeId]（空字符串表示未确认分区）。
  String get accountScopeIdOrEmpty => accountScopeId;

  /// 最近一次 `/api/me` 确认的身份（服务端实例 + 成员）。
  ConfirmedIdentity? confirmedIdentity;

  /// 服务端实例标识（`/api/me` 返回的 `instance`；旧服务端为空字符串）。
  String? serverInstance;

  /// 会话代次：切换账号/分区后自增。异步回包在写内存/写盘前核对，
  /// 旧账号/旧配置的晚到响应直接丢弃（「旧请求晚回」）。
  int _sessionGen = 0;

  /// 当前会话代次（测试与诊断用）。
  int get sessionGen => _sessionGen;

  /// 账号会话标识：会话代次 + 当前成员 + 服务入口。
  /// 登录、退出、换成员或切换服务地址后都会变化；页面在发出请求前捕获它，
  /// 回包时若已变化则整份丢弃，避免旧成员的晚到响应写入新成员画面。
  String get sessionIdentityKey =>
      '$_sessionGen|${currentMember?['id']?.toString() ?? ''}|${serverUrl.trim()}';

  /// 当前离线启动已记住的成员 ID（`currentMember` 尚未恢复时用于定位该成员的分区队列）。
  String _accountMemberId = '';

  /// P0-C §5.1 冷启动阶段：本地缓存就绪 / 当前页关键资源就绪 / 后台同步完成。
  bool initLocalReady = false;
  bool initCurrentPageReady = false;
  bool initBackgroundDone = false;

  /// 仅对「账号数据 key」使用分区前缀的 prefs 视图；未确认分区时与原 key 完全一致。
  ScopedPrefs _prefsFor(SharedPreferences prefs) =>
      ScopedPrefs(prefs, accountScopeId);

  /// 字体缩放（长辈模式默认 1.2）
  double fontScale = 1.0;

  /// v2.1 P1-B §8 D：全局外观版本号（主题色 / 深色模式 / 字号）。
  /// 根部 MaterialApp 壳只监听它；普通数据变化不递增，由各页面/卡片订阅自己的数据源。
  final ValueNotifier<int> uiRevision = ValueNotifier<int>(0);

  bool _uiRevisionDisposed = false;
  bool _disposed = false;

  void _notifyGlobalUi() {
    if (_uiRevisionDisposed) return;
    uiRevision.value = uiRevision.value + 1;
  }

  /// 学期第一周周一（YYYY-MM-DD，用于计算当前周次与单双周）
  String termStartDate = '2026-09-07';

  bool isSyncing = false;
  bool isGeneratingBriefing = false;
  bool isGeneratingReport = false;
  String? lastSyncTime;
  String? lastError;

  /// 当前/最近一轮同步开始时间（用于「更新中，已等待 X 秒」等刷新状态提示）。
  DateTime? syncStartedAt;

  /// 最近一次成功同步的时间（`syncAll` / `syncResource` / 写后刷新都会更新）。
  DateTime? lastSyncedAt;

  /// 各资源最近一次同步失败的原因（key 为资源名，如 `todos`）；
  /// 单个资源失败不影响其他资源与本地缓存，成功后自动移除该 key。
  Map<String, String> syncErrors = <String, String>{};

  /// 回收站列表（`loadRecycleBin()` 填充）。
  List<Map<String, dynamic>> recycleItems = <Map<String, dynamic>>[];

  /// 增量同步游标：资源名 → 已拉取到的最大 `change_seq`（持久化在 `sync_cursor_v1`）。
  Map<String, int> _syncCursor = <String, int>{};
  static const String _kSyncCursorPrefsKey = 'sync_cursor_v1';

  // ===== v2.1 P1-A/P1-B：批量拉取 / 调度 / 本地事务增量 / 局部缓存诊断 =====

  /// `/api/me` 最近一次声明的能力（无则 null）。
  Map<String, dynamic>? serverCapabilities;

  /// `/api/me`（或批量响应）最近一次返回的 trips 权限版本号（无则 null）。
  int? serverTripsPermVersion;

  /// 已确认不支持的批量接口实例 ID（scoped prefs key `sync_batch_unsupported_instance_v1`）。
  String? _batchUnsupportedInstance;
  static const String _kBatchUnsupportedPrefsKey =
      'sync_batch_unsupported_instance_v1';

  /// 因服务端实际返回 404/405/400（不支持）而标记的实例 ID：同一实例即使 `/api/me`
  /// 仍声明支持也不再重复尝试批量接口，直到实例变化。
  String? _batchPullFailedInstance;
  static const String _kBatchPullFailedPrefsKey =
      'sync_batch_pull_failed_instance_v1';

  /// 最近一轮同步使用的资源传输方式：`'batch'` / `'legacy'`（无则 null）。
  String? lastSyncTransport;

  /// v2.2 §3.1：最近一次同步链的脱敏指标（耗时/传输方式/成功失败资源数等，不含密钥与正文）。
  Map<String, dynamic>? lastSyncMetrics;

  /// 最近一轮 legacy 同步的细分方式（`legacy_scheduled` / `legacy_batches`）。
  String? _legacyTransportKind;

  /// 最近一轮 syncAll 内 flushOutbox 已送达条数（指标用）。
  int _lastSyncOutboxFlushed = 0;

  /// 最近一轮 syncAll 内批量拉取请求次数（指标用）。
  int _syncBatchRequestsThisRun = 0;

  /// 诊断/测试：最近一轮是否使用了批量拉取。
  bool get debugBatchPullUsed => lastSyncTransport == 'batch';

  /// 批量拉取是否可用：开关开启 + 已确认服务端实例 + 该实例未被标记为不支持。
  bool get batchPullEnabled {
    final inst = serverInstance ?? '';
    return SyncToggles.instance.batchPull &&
        inst.isNotEmpty &&
        _batchUnsupportedInstance != inst;
  }

  /// 当前页关键资源（批量请求优先处理；调度器给较高优先级）。
  List<String> currentPageResources = <String>[
    'todos',
    'transactions',
    'budgets',
    'events',
    'family_messages',
  ];

  /// 设置当前页资源（过滤到已知资源；'family_messages' 作为 'messages' 别名保留）。
  void setCurrentPageResources(Iterable<String> resources) {
    final known = _allSyncResourceSet;
    final next = <String>[];
    for (final raw in resources) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final normalized = _normalizePriorityResource(trimmed);
      if (!known.contains(normalized)) continue;
      if (!next.contains(normalized)) next.add(normalized);
    }
    if (next.isNotEmpty) currentPageResources = next;
  }

  static const List<String> _allSyncResources = <String>[
    'todos',
    'goals',
    'transactions',
    'inbox',
    'metrics',
    'subscriptions',
    'certificates',
    'trips',
    'assets',
    'reports',
    'messages',
    'courses',
    'exams',
    'budgets',
    'wishlist',
    'events',
    'shopping',
    'chores',
    'grades',
    'medications',
    'packages',
    'pantry-items',
    'recipes',
    'meal-plans',
    'ingredient-aliases',
    'member-settings',
    'recurring-rules',
    'family-photos',
    'focus-sessions',
    'homework',
    'shift-templates',
    'shift-exceptions',
    'task-handoffs',
    'trip-participants',
    'trip-memories',
  ];

  static final Set<String> _allSyncResourceSet = _allSyncResources.toSet();

  static String _normalizePriorityResource(String resource) =>
      resource == 'family_messages' ? 'messages' : resource;

  /// 最近一轮批量同步后仍未完成（deferred）的资源（诊断用）。
  Set<String> deferredResources = <String>{};

  /// 本地库事务增量写入结果（资源名 → 'applied:commitN' / 'skipped' / 'error'）。
  Map<String, String> localDeltaStatus = <String, String>{};
  String? lastLocalDeltaResult;

  // ===== v2.3 §13.2：分资源同步诊断（仅内存，按账号分区隔离） =====

  /// 资源名 → 诊断（最后尝试/最后成功/状态/脱敏错误码/传输方式）。
  /// 切换账号/退出登录（`_resetAccountMemory`）时清空；旧会话晚到回包由 `_sessionGen` 拦截。
  final Map<String, ResourceSyncDiagnostic> _resourceDiag =
      <String, ResourceSyncDiagnostic>{};

  /// 每资源同步诊断（含待发数与最老等待时长）：
  /// - 待发数 = 该资源的 outbox pending/failed 条目；`messages` 另计聊天待发队列；
  /// - 最老等待 = 上述条目中最老一条的已等待毫秒数；
  /// - 未尝试过但存在待发条目的资源补一条 `deferred` 记录（lastAttempt 为 null）。
  Map<String, ResourceSyncDiagnostic> get resourceDiagnostics {
    final merged = <String, ResourceSyncDiagnostic>{..._resourceDiag};
    final now = DateTime.now();
    final waits = <String, List<int>>{};
    void addWait(String rawResource, String? createdAtRaw) {
      final res = _normalizePriorityResource(rawResource.trim());
      if (res.isEmpty) return;
      final age = ageMsSinceRaw(createdAtRaw, now: now) ?? 0;
      waits.putIfAbsent(res, () => <int>[]).add(age);
    }

    for (final e in outbox.entries) {
      if (e.isPending || e.isFailed) addWait(e.resource, e.createdAt);
    }
    final q = _currentChatQueue;
    if (q != null) {
      for (final p in q.entries) {
        if (p.status == FamilyChatStatus.pending ||
            p.status == FamilyChatStatus.uploading ||
            p.status == FamilyChatStatus.unknown ||
            p.status == FamilyChatStatus.failed) {
          addWait('messages', p.createdAtLocal);
        }
      }
    }
    for (final entry in waits.entries) {
      final ages = entry.value;
      if (ages.isEmpty) continue;
      final oldest = ages.reduce((a, b) => a >= b ? a : b);
      final cur = merged[entry.key];
      if (cur == null) {
        merged[entry.key] = ResourceSyncDiagnostic(
          resource: entry.key,
          status: SyncDiagStatus.deferred,
          transport: SyncDiagTransport.legacy,
          pendingCount: ages.length,
          oldestWaitMs: oldest,
        );
      } else {
        merged[entry.key] = cur.copyWith(
          pendingCount: ages.length,
          oldestWaitMs: oldest,
        );
      }
    }
    return Map<String, ResourceSyncDiagnostic>.unmodifiable(merged);
  }

  /// 聊天待发队列（当前账号分区）待发送条数（pending/uploading/unknown）。
  int get chatPendingCount {
    final q = _currentChatQueue;
    if (q == null) return 0;
    return q.entries
        .where(
          (e) =>
              e.status == FamilyChatStatus.pending ||
              e.status == FamilyChatStatus.uploading ||
              e.status == FamilyChatStatus.unknown,
        )
        .length;
  }

  /// 聊天待发队列中失败（failed）条数。
  int get chatFailedCount {
    final q = _currentChatQueue;
    if (q == null) return 0;
    return q.entries.where((e) => e.status == FamilyChatStatus.failed).length;
  }

  /// 聊天待发队列最老一条的已等待毫秒数（无则 null）。
  int? get oldestChatWaitMs {
    final q = _currentChatQueue;
    if (q == null || q.entries.isEmpty) return null;
    int? oldest;
    final now = DateTime.now();
    for (final e in q.entries) {
      final age = ageMsSinceRaw(e.createdAtLocal, now: now);
      if (age == null) continue;
      if (oldest == null || age > oldest) oldest = age;
    }
    return oldest;
  }

  /// outbox 待发/失败条目中最老一条的已等待毫秒数（无则 null）。
  int? get oldestOutboxWaitMs {
    int? oldest;
    final now = DateTime.now();
    for (final e in outbox.entries) {
      if (!(e.isPending || e.isFailed)) continue;
      final age = ageMsSinceRaw(e.createdAt, now: now);
      if (age == null) continue;
      if (oldest == null || age > oldest) oldest = age;
    }
    return oldest;
  }

  void _diagMarkAttempt(
    String resource, {
    required String transport,
    String status = SyncDiagStatus.running,
    int? gen,
  }) {
    if (gen != null && gen != _sessionGen) return;
    final cur = _resourceDiag[resource];
    _resourceDiag[resource] =
        (cur ?? ResourceSyncDiagnostic(resource: resource)).copyWith(
          lastAttemptAt: DateTime.now(),
          status: status,
          transport: transport,
          clearErrorCode: true,
        );
  }

  void _diagMarkSuccess(
    String resource, {
    required String transport,
    int? gen,
  }) {
    if (gen != null && gen != _sessionGen) return;
    final now = DateTime.now();
    final cur = _resourceDiag[resource];
    _resourceDiag[resource] =
        (cur ?? ResourceSyncDiagnostic(resource: resource)).copyWith(
          lastAttemptAt: now,
          lastSuccessAt: now,
          status: SyncDiagStatus.ok,
          transport: transport,
          clearErrorCode: true,
        );
  }

  void _diagMarkFailed(
    String resource,
    Object error, {
    String transport = SyncDiagTransport.legacy,
    int? gen,
  }) {
    _diagMarkFailedCode(
      resource,
      sanitizeSyncError(error),
      transport: transport,
      gen: gen,
    );
  }

  void _diagMarkFailedCode(
    String resource,
    String errorCode, {
    String transport = SyncDiagTransport.legacy,
    int? gen,
  }) {
    if (gen != null && gen != _sessionGen) return;
    final now = DateTime.now();
    final cur = _resourceDiag[resource];
    _resourceDiag[resource] =
        (cur ?? ResourceSyncDiagnostic(resource: resource)).copyWith(
          lastAttemptAt: now,
          status: SyncDiagStatus.failed,
          errorCode: errorCode,
          transport: transport,
        );
  }

  /// 记录「延后」（批量 deferred / rebuild 待重试 / 剩余未完成）：不刷新 lastSuccessAt。
  void _diagMarkDeferred(
    String resource, {
    String transport = SyncDiagTransport.batch,
    int? gen,
  }) {
    if (gen != null && gen != _sessionGen) return;
    final cur = _resourceDiag[resource];
    final now = DateTime.now();
    _resourceDiag[resource] =
        (cur ?? ResourceSyncDiagnostic(resource: resource)).copyWith(
          lastAttemptAt: cur?.lastAttemptAt ?? now,
          status: SyncDiagStatus.deferred,
          transport: transport,
          clearErrorCode: true,
        );
  }

  /// 记录「跳过」（如未知资源名/开关跳过）：不刷新 lastSuccessAt。
  void _diagMarkSkipped(
    String resource, {
    String transport = SyncDiagTransport.legacy,
    int? gen,
  }) {
    if (gen != null && gen != _sessionGen) return;
    final now = DateTime.now();
    final cur = _resourceDiag[resource];
    _resourceDiag[resource] =
        (cur ?? ResourceSyncDiagnostic(resource: resource)).copyWith(
          lastAttemptAt: now,
          status: SyncDiagStatus.skipped,
          transport: transport,
          clearErrorCode: true,
        );
  }

  /// 最近一次缓存保存会话写入的 cache key 集合（诊断/测试用）。
  Set<String> lastSavedCacheResources = <String>{};
  int cacheSaveCount = 0;

  /// 数据变化计数（任何资源合并/乐观写都会自增；本地库镜像 key 用）。
  int dataChangeTick = 0;

  void _bumpDataChangeTick() {
    dataChangeTick++;
  }

  /// 调度器/旧路径统一的资源任务状态镜像（诊断/测试用）。
  final Map<String, SyncTaskState> _syncTaskStates = <String, SyncTaskState>{};
  Map<String, SyncTaskState> get syncTaskStates =>
      Map<String, SyncTaskState>.unmodifiable(_syncTaskStates);

  /// 测试可注入的本地库打开方式（默认 `LocalDatabase.open()`）。
  Future<LocalDatabase> Function()? localDbOpener;

  /// 本轮已完成/失败的当前页资源。
  final Set<String> _completedPageResources = <String>{};

  /// 本轮需要强制的 rebuild（rebuild_required 后下一轮全量重建）。
  final Set<String> _forceRebuildResources = <String>{};

  void _markResourceSettled(String resource) {
    final normalized = _normalizePriorityResource(resource);
    _completedPageResources.add(normalized);
    if (initCurrentPageReady) return;
    final page = currentPageResources.map(_normalizePriorityResource).toSet();
    if (page.isNotEmpty && page.every(_completedPageResources.contains)) {
      initCurrentPageReady = true;
      notifyListeners();
    }
  }

  void _loadBatchUnsupported(SharedPreferences prefs) {
    try {
      final scoped = _prefsFor(prefs);
      _batchUnsupportedInstance = scoped.getString(_kBatchUnsupportedPrefsKey);
      _batchPullFailedInstance = scoped.getString(_kBatchPullFailedPrefsKey);
    } catch (_) {
      _batchUnsupportedInstance = null;
      _batchPullFailedInstance = null;
    }
  }

  Future<void> _persistBatchUnsupported(
    String instance, {
    bool pullFailed = false,
  }) async {
    _batchUnsupportedInstance = instance;
    if (pullFailed) _batchPullFailedInstance = instance;
    try {
      final prefs = await SharedPreferences.getInstance();
      final scoped = _prefsFor(prefs);
      if (instance.isNotEmpty) {
        await scoped.setString(_kBatchUnsupportedPrefsKey, instance);
        if (pullFailed) {
          await scoped.setString(_kBatchPullFailedPrefsKey, instance);
        }
      }
    } catch (_) {}
  }

  // ===== v1.7 权限版本号（trips 可见性/归属/删除变化后刷新本地缓存）=====
  PermVersionWatcher? _permWatcher;
  bool _permRefreshInFlight = false;

  /// 正在清缓存 + 重拉 trip 相关数据；UI 可选显示「权限更新中」。
  bool permSyncPending = false;

  /// 权限检查失败/重拉未完成时的提示（null 表示正常）；UI 可选显示该文案。
  String? permVersionError;

  /// 受 trips 权限变化影响的资源：任一重拉失败都不 markApplied，下次重试。
  static const Set<String> _permScopedResources = <String>{
    'trips',
    'trip-participants',
    'trip-memories',
    'family-photos',
    'reports',
  };

  OutboxService? _outbox;

  /// 离线写队列（懒加载；`init()` 时绑定 SharedPreferences 并载入已持久化条目）。
  OutboxService get outbox => _outbox ??= OutboxService();

  /// 队列中待发送（pending）的写操作数量。
  int get pendingOutboxCount => outbox.pendingCount;

  /// 队列中发送失败（failed，需手动重试）的写操作数量。
  int get failedOutboxCount => outbox.failedCount;

  /// 兼容旧命名：`isSyncing` 的 getter 别名。
  bool get syncing => isSyncing;

  /// v2.3 B1：统一待核对计数（本机通知 + 待确认流水 + 入站事件，按明确关联去重）。
  /// 与核对页、待办私有卡、首页摘要、侧栏、小组件共用 [reconcileBoard] 这一个数据源。
  int get pendingReviewCount => reconcileBoard.count;
  bool get hasPendingPaymentReviews => reconcileBoard.count > 0;

  /// v2.0：当前成员待核对交易（confirm_status=pending 且未软删；未登录时包含全部 pending）。
  List<Map<String, dynamic>> get pendingTransactions {
    final myId = currentMember?['id']?.toString() ?? '';
    return transactions.where((tx) {
      if (tx['confirm_status'] != 'pending') return false;
      final deleted = tx['deleted_at']?.toString().trim() ?? '';
      if (deleted.isNotEmpty && deleted != 'null') return false;
      if (myId.isEmpty) return true;
      final owner = tx['owner_id']?.toString() ?? '';
      return owner.isEmpty || owner == myId;
    }).toList();
  }

  /// 待核对交易金额合计（元），用于首页/趋势提示「另有 ¥xx 待核对」。
  double get pendingTransactionAmount => pendingTransactions.fold<double>(
    0,
    (sum, tx) => sum + ((tx['amount'] as num?)?.toDouble() ?? 0),
  );

  /// v2.3 B1：统一待核对总数（不再简单相加 pending 交易与本机通知，避免同一笔被重复计数）。
  int get pendingReviewTotal => reconcileBoard.count;

  /// v2.0：低风险自动确认开关（缺省开启；仅在 memberSettings.auto_confirm_payments
  /// 显式为 false/0 时关闭）。关闭后所有支付通知都进入待核对。
  bool get autoConfirmPayments {
    final v = memberSettings?['auto_confirm_payments'];
    return !(v == false ||
        v == 0 ||
        v?.toString().trim().toLowerCase() == 'false');
  }

  bool get isConfigured =>
      serverUrl.trim().isNotEmpty && apiKey.trim().isNotEmpty;
  bool get isAdmin => currentMember?['role'] == 'admin';

  LifeOsApiClient get client =>
      LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    // v2.1：同步批开关尽早载入（本机开关，离线可读；默认全部开启）。
    try {
      await SyncToggles.instance.load(prefs);
    } catch (_) {}
    serverUrl = prefs.getString('server_url') ?? serverUrl;
    apiKey = prefs.getString('api_key') ?? '';
    final regionLabel = prefs.getString('region_label');
    final customProv = prefs.getString('region_province');
    final customCity = prefs.getString('region_city');
    final customDist = prefs.getString('region_district') ?? '';
    final savedLat = _readPrefsDouble(prefs, 'region_lat');
    final savedLng = _readPrefsDouble(prefs, 'region_lng');
    final hasSavedGeo = _validCoord(savedLat, savedLng);
    if (customProv != null && customCity != null && regionLabel != null) {
      region = RegionOption(
        label: regionLabel,
        cityQuery: customCity,
        province: customProv,
        district: customDist,
        provinceCode: prefs.getString('region_province_code') ?? '',
        cityCode: prefs.getString('region_city_code') ?? '',
        districtCode: prefs.getString('region_district_code') ?? '',
        lat: hasSavedGeo ? savedLat : null,
        lng: hasSavedGeo ? savedLng : null,
      );
    } else if (regionLabel != null) {
      region = kChinaRegions.firstWhere(
        (r) => r.label == regionLabel,
        orElse: () => kChinaRegions.first,
      );
    }
    showAiDeals = prefs.getBool('show_ai_deals') ?? true;
    enableMetricsTracking = prefs.getBool('enable_metrics_tracking') ?? false;
    showAdminFamilyLedger = prefs.getBool('show_admin_family_ledger') ?? false;
    themeKey = prefs.getString('theme_key') ?? 'blue';
    darkMode = prefs.getBool('dark_mode') ?? false;
    sceneMode = prefs.getString('scene_mode') ?? 'student';
    sceneAuto = prefs.getBool(_kSceneAutoPrefs) ?? true;
    explicitRole = prefs.getString(_kExplicitRolePrefs) ?? '';
    scenePolicy = _decodeScenePolicy(prefs.getString(_kScenePolicyPrefs));
    manualContextScenes = _decodeSceneMap(
      prefs.getString(_kManualContextScenesPrefs),
    );
    sceneSwitchNotice = SceneSwitchNotice.fromJsonString(
      prefs.getString(_kSceneNoticePrefs),
    );
    _prefsCache = prefs;
    fontScale = prefs.getDouble('font_scale') ?? 1.0;
    // v2.1 P1-B §8 D：启动读盘即带入已持久化的主题/深色/字号 → 根部壳需要重取外观。
    _notifyGlobalUi();
    termStartDate = prefs.getString('term_start_date') ?? '2026-09-07';
    customBriefingTopics = prefs.getStringList('custom_briefing_topics') ?? [];
    customBriefingUrls = prefs.getStringList('custom_briefing_urls') ?? [];
    briefingNewsCount = prefs.getInt('briefing_news_count') ?? 15;
    blockedPaymentKeywords =
        prefs.getStringList(_kBlockedPaymentKeywords) ?? <String>[];
    final rawTpl = prefs.getString('quick_expense_templates');
    if (rawTpl != null && rawTpl.isNotEmpty) {
      try {
        quickExpenseTemplates = (jsonDecode(rawTpl) as List<dynamic>)
            .cast<Map<String, dynamic>>();
      } catch (_) {}
    }

    // v2.1 P0-A §3.2.3：离线首启只读上次已确认归属的分区；没有确认记录时沿用旧版
    // 未分区读（首次升级 / 未验证身份），待 `/api/me` 确认后再迁移或封存旧数据。
    final last = AccountScope.lastConfirmedFor(prefs, serverUrl);
    if (last != null) {
      accountScopeKey = last.scopeKey;
      confirmedIdentity = last;
      serverInstance = last.instanceId;
      _accountMemberId = last.memberId;
    }
    final scoped = _prefsFor(prefs);
    lastSyncTime = scoped.getString('last_sync_time');

    final cachedId = scoped.getString('cache_member_id');
    if (cachedId != null && cachedId.isNotEmpty) {
      final raw = scoped.getString('insight_$cachedId');
      if (raw != null) {
        try {
          latestMonthlyInsight = jsonDecode(raw) as Map<String, dynamic>;
        } catch (_) {}
      }
    }
    outbox.attach(prefs, storageKey: scoped.key(kOutboxPrefsKey));
    _loadSyncCursor(prefs);
    _loadBatchUnsupported(prefs);
    _loadCache(prefs);
    // v1.8.1 O6：冷启动优先直读本地 SQLite（transactions / messages / trips），
    // 断网或弱网首屏也能立即拿到上次同步的数据；失败时静默回退 prefs 缓存。
    await _loadLocalDbFirst();
    try {
      await _ensureChatQueue();
    } catch (e) {
      debugPrint('恢复家庭聊天待发队列失败：$e');
    }
    // v1.9：恢复本机待核对通知缓存（按当前分区，失败静默）。
    try {
      await _restorePaymentReviewCache();
    } catch (_) {}
    // v2.0：加载缓存/设置后推断一次角色与情境（纯本地、无网络；不阻塞首帧）。
    await refreshSceneContext();
    // P0-C §5.1：本地阶段就绪即通知界面（网络再慢也能先显示缓存）。
    initLocalReady = true;
    if (!isConfigured) {
      initCurrentPageReady = true;
      initBackgroundDone = true;
    }
    notifyListeners();

    if (!isConfigured) return;
    await _initRemoteAfterLocal();
  }

  /// P0-C §5.1：本地缓存就绪之后的远端阶段（同步确认身份 → 补发离线写队列 → 地区/简报校正）。
  /// P0-A：`/api/me` 确认身份之前不补发离线写队列（同成员编号的另一个实例/账号不能收到旧队列）。
  /// 独立成方法便于 [init] 在本地阶段后先通知一次，再等待网络。
  Future<void> _initRemoteAfterLocal() async {
    try {
      // 待发送写操作在 syncAll 内由 `/api/me` 确认账号分区之后再补发（见 _syncAllImpl），
      // failed 的 4xx 需用户手动重试，不自动重发。
      await syncAll();
      // 当前页关键资源就绪（本阶段：整轮 syncAll 返回；下一阶段由调度器按资源推进）。
      if (!initCurrentPageReady) {
        initCurrentPageReady = true;
        notifyListeners();
      }
      // 1.4.4 及以前切换地区只改本地、没同步 weather_city：启动后静默补齐一次，让定时简报 /
      // AI 助手拿到与首页一致的地区；失败不影响使用（main 里 init 不阻塞首帧）。
      if (lastError == null) {
        final city = regionWeatherCity(region);
        if (city.isNotEmpty &&
            (memberSettings?['weather_city']?.toString() ?? '') != city) {
          // 服务端 weather_city 校正成功后，今日简报可能还是旧地区（如 Beijing）生成的：
          // 立即按当前地区重新生成一次，失败只记日志、不阻断启动。
          final synced = await _syncWeatherCity();
          if (synced) {
            try {
              await generateBriefingForCurrentRegion();
            } catch (e) {
              debugPrint('启动后按当前地区刷新简报失败：$e');
            }
          }
        }
      }
    } catch (e) {
      debugPrint('启动远端同步失败：$e');
    } finally {
      initCurrentPageReady = true;
      initBackgroundDone = true;
      notifyListeners();
    }
  }

  /// v1.8.1 O6：冷启动直读 Drift 本地库，覆盖 transactions / messages / trips。
  /// 本地库为空（尚未镜像/迁移）或平台不可用时保持 prefs 缓存不动，绝不阻塞启动。
  /// v2.1：按当前账号分区读取（未确认分区时读旧版 scope='' 的行）。
  Future<void> _loadLocalDbFirst() async {
    try {
      final scope = accountScopeKey;
      final db = await LocalDatabase.open().timeout(const Duration(seconds: 2));
      final tx = await db
          .readCanonicalRows('transactions', scope: scope)
          .timeout(const Duration(seconds: 2));
      final msgs = await db
          .readCanonicalRows('family_messages', scope: scope)
          .timeout(const Duration(seconds: 2));
      final tripsRows = await db
          .readCanonicalRows('trips', scope: scope)
          .timeout(const Duration(seconds: 2));
      if (scope != accountScopeKey) return;
      if (tx.isNotEmpty) transactions = tx;
      if (msgs.isNotEmpty) messages = msgs;
      if (tripsRows.isNotEmpty) trips = tripsRows;
    } catch (e) {
      debugPrint('冷启动直读本地库失败（回退缓存）：$e');
    }
  }

  void _loadCache(SharedPreferences prefs) {
    final scoped = _prefsFor(prefs);
    final rawBrief = scoped.getString('cache_briefing');
    if (rawBrief != null) {
      try {
        final cached = jsonDecode(rawBrief) as Map<String, dynamic>;
        final cachedRegion = cached['_client_region']?.toString();
        // 缓存简报若属于其他地区（例如上次切换地区失败/旧版本缓存），不再拿旧地区价格冒充当前地区
        if (cachedRegion == null || cachedRegion == region.label) {
          briefing = cached;
        }
      } catch (_) {}
    }

    todos = _decodeList(scoped.getString('cache_todos'));
    goals = _decodeList(scoped.getString('cache_goals'));
    inbox = _decodeList(scoped.getString('cache_inbox'));
    transactions = _decodeList(scoped.getString('cache_transactions'));
    metrics = _decodeList(scoped.getString('cache_metrics'));
    subscriptions = _decodeList(scoped.getString('cache_subscriptions'));
    certificates = _decodeList(scoped.getString('cache_certificates'));
    trips = _decodeList(scoped.getString('cache_trips'));
    assets = _decodeList(scoped.getString('cache_assets'));
    reports = _decodeList(scoped.getString('cache_reports'));
    messages = _decodeList(scoped.getString('cache_messages'));
    courses = _decodeList(scoped.getString('cache_courses'));
    exams = _decodeList(scoped.getString('cache_exams'));
    budgets = _decodeList(scoped.getString('cache_budgets'));
    familyMembers = _decodeList(scoped.getString('cache_family_members'));
    wishlist = _decodeList(scoped.getString('cache_wishlist'));
    events = _decodeList(scoped.getString('cache_events'));
    shopping = _decodeList(scoped.getString('cache_shopping'));
    chores = _decodeList(scoped.getString('cache_chores'));
    grades = _decodeList(scoped.getString('cache_grades'));
    medications = _decodeList(scoped.getString('cache_medications'));
    packages = _decodeList(scoped.getString('cache_packages'));
    pickupCards = _decodeList(scoped.getString('cache_pickup_cards'));
    pantryItems = _decodeList(scoped.getString('cache_pantry_items'));
    recipes = _decodeList(scoped.getString('cache_recipes'));
    mealPlans = _decodeList(scoped.getString('cache_meal_plans'));
    ingredientAliases = _decodeList(
      scoped.getString('cache_ingredient_aliases'),
    );
    recurringRules = _decodeList(scoped.getString('cache_recurring_rules'));
    familyPhotos = _decodeList(scoped.getString('cache_family_photos'));
    focusSessions = _decodeList(scoped.getString('cache_focus_sessions'));
    homework = _decodeList(scoped.getString('cache_homework'));
    shiftTemplates = _decodeList(scoped.getString('cache_shift_templates'));
    shiftExceptions = _decodeList(scoped.getString('cache_shift_exceptions'));
    taskHandoffs = _decodeList(scoped.getString('cache_task_handoffs'));
    tripParticipants = _decodeList(scoped.getString('cache_trip_participants'));
    tripMemories = _decodeList(scoped.getString('cache_trip_memories'));
  }

  List<Map<String, dynamic>> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    try {
      return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveCache({Set<String>? resources}) async {
    final prefs = await SharedPreferences.getInstance();
    // 捕获写入开始时的分区：账号切换后的旧回包不得写到新账号的 key。
    final scoped = _prefsFor(prefs);
    final saved = <String>{};
    if (resources == null) {
      // 全量保存：与旧版行为一致（所有缓存 key + lastSyncTime + 游标）。
      if (briefing != null) {
        await scoped.setString('cache_briefing', jsonEncode(briefing));
        saved.add('cache_briefing');
      }
      for (final entry in _allCacheEntries()) {
        await scoped.setString(entry.$1, jsonEncode(entry.$2));
        saved.add(entry.$1);
      }
      if (lastSyncTime != null) {
        await scoped.setString('last_sync_time', lastSyncTime!);
      }
      await _persistSyncCursorSerialized(prefs);
      lastSavedCacheResources = saved;
      cacheSaveCount++;
      return;
    }
    // 局部保存：只写给定资源对应的缓存 key；不写 lastSyncTime / 游标。
    for (final resource in resources) {
      final key = _cacheKeyForResource(resource);
      if (key == null) continue;
      if (key == 'cache_briefing') {
        if (briefing == null) continue;
        await scoped.setString(key, jsonEncode(briefing));
        saved.add(key);
        continue;
      }
      final list = _listForCacheKey(key);
      if (list == null) continue;
      await scoped.setString(key, jsonEncode(list));
      saved.add(key);
    }
    if (saved.isNotEmpty) {
      lastSavedCacheResources = <String>{...lastSavedCacheResources, ...saved};
      cacheSaveCount++;
    }
  }

  /// 保存同步元数据（lastSyncTime + 串行化游标）；用于同步轮末，替代全量缓存重写。
  Future<void> _saveSyncMetadata() async {
    final prefs = await SharedPreferences.getInstance();
    final scoped = _prefsFor(prefs);
    if (lastSyncTime != null) {
      await scoped.setString('last_sync_time', lastSyncTime!);
    }
    await _persistSyncCursorSerialized(prefs);
  }

  /// 资源名 → 缓存 key（null 表示该资源没有本地列表缓存）。
  static String? _cacheKeyForResource(String resource) {
    switch (resource) {
      case 'todos':
        return 'cache_todos';
      case 'goals':
        return 'cache_goals';
      case 'inbox':
        return 'cache_inbox';
      case 'transactions':
        return 'cache_transactions';
      case 'metrics':
        return 'cache_metrics';
      case 'subscriptions':
        return 'cache_subscriptions';
      case 'certificates':
        return 'cache_certificates';
      case 'trips':
        return 'cache_trips';
      case 'assets':
        return 'cache_assets';
      case 'reports':
        return 'cache_reports';
      case 'messages':
      case 'family_messages':
        return 'cache_messages';
      case 'courses':
        return 'cache_courses';
      case 'exams':
        return 'cache_exams';
      case 'budgets':
        return 'cache_budgets';
      case 'family-members':
        return 'cache_family_members';
      case 'wishlist':
        return 'cache_wishlist';
      case 'events':
        return 'cache_events';
      case 'shopping':
        return 'cache_shopping';
      case 'chores':
        return 'cache_chores';
      case 'grades':
        return 'cache_grades';
      case 'medications':
        return 'cache_medications';
      case 'packages':
        return 'cache_packages';
      case 'pickup-cards':
        return 'cache_pickup_cards';
      case 'pantry-items':
        return 'cache_pantry_items';
      case 'recipes':
        return 'cache_recipes';
      case 'meal-plans':
        return 'cache_meal_plans';
      case 'ingredient-aliases':
        return 'cache_ingredient_aliases';
      case 'member-settings':
        return null;
      case 'recurring-rules':
        return 'cache_recurring_rules';
      case 'family-photos':
        return 'cache_family_photos';
      case 'focus-sessions':
        return 'cache_focus_sessions';
      case 'homework':
        return 'cache_homework';
      case 'shift-templates':
        return 'cache_shift_templates';
      case 'shift-exceptions':
        return 'cache_shift_exceptions';
      case 'task-handoffs':
        return 'cache_task_handoffs';
      case 'trip-participants':
        return 'cache_trip_participants';
      case 'trip-memories':
        return 'cache_trip_memories';
      case 'briefing':
        return 'cache_briefing';
      default:
        return null;
    }
  }

  /// 缓存 key → 对应的内存列表（与 [_loadCache] 的 key 一一对应）。
  List<Map<String, dynamic>>? _listForCacheKey(String key) {
    switch (key) {
      case 'cache_todos':
        return todos;
      case 'cache_goals':
        return goals;
      case 'cache_inbox':
        return inbox;
      case 'cache_transactions':
        return transactions;
      case 'cache_metrics':
        return metrics;
      case 'cache_subscriptions':
        return subscriptions;
      case 'cache_certificates':
        return certificates;
      case 'cache_trips':
        return trips;
      case 'cache_assets':
        return assets;
      case 'cache_reports':
        return reports;
      case 'cache_messages':
        return messages;
      case 'cache_courses':
        return courses;
      case 'cache_exams':
        return exams;
      case 'cache_budgets':
        return budgets;
      case 'cache_family_members':
        return familyMembers;
      case 'cache_wishlist':
        return wishlist;
      case 'cache_events':
        return events;
      case 'cache_shopping':
        return shopping;
      case 'cache_chores':
        return chores;
      case 'cache_grades':
        return grades;
      case 'cache_medications':
        return medications;
      case 'cache_packages':
        return packages;
      case 'cache_pickup_cards':
        return pickupCards;
      case 'cache_pantry_items':
        return pantryItems;
      case 'cache_recipes':
        return recipes;
      case 'cache_meal_plans':
        return mealPlans;
      case 'cache_ingredient_aliases':
        return ingredientAliases;
      case 'cache_recurring_rules':
        return recurringRules;
      case 'cache_family_photos':
        return familyPhotos;
      case 'cache_focus_sessions':
        return focusSessions;
      case 'cache_homework':
        return homework;
      case 'cache_shift_templates':
        return shiftTemplates;
      case 'cache_shift_exceptions':
        return shiftExceptions;
      case 'cache_task_handoffs':
        return taskHandoffs;
      case 'cache_trip_participants':
        return tripParticipants;
      case 'cache_trip_memories':
        return tripMemories;
      default:
        return null;
    }
  }

  /// 全量缓存时写入的所有 (key, 列表) 对（与旧版 `_saveCache` 的 key 集合一致）。
  List<(String, List<Map<String, dynamic>>)> _allCacheEntries() =>
      <(String, List<Map<String, dynamic>>)>[
        ('cache_todos', todos),
        ('cache_goals', goals),
        ('cache_inbox', inbox),
        ('cache_transactions', transactions),
        ('cache_metrics', metrics),
        ('cache_subscriptions', subscriptions),
        ('cache_certificates', certificates),
        ('cache_trips', trips),
        ('cache_assets', assets),
        ('cache_reports', reports),
        ('cache_messages', messages),
        ('cache_courses', courses),
        ('cache_exams', exams),
        ('cache_budgets', budgets),
        ('cache_family_members', familyMembers),
        ('cache_wishlist', wishlist),
        ('cache_events', events),
        ('cache_shopping', shopping),
        ('cache_chores', chores),
        ('cache_grades', grades),
        ('cache_medications', medications),
        ('cache_packages', packages),
        ('cache_pickup_cards', pickupCards),
        ('cache_pantry_items', pantryItems),
        ('cache_recipes', recipes),
        ('cache_meal_plans', mealPlans),
        ('cache_ingredient_aliases', ingredientAliases),
        ('cache_recurring_rules', recurringRules),
        ('cache_family_photos', familyPhotos),
        ('cache_focus_sessions', focusSessions),
        ('cache_homework', homework),
        ('cache_shift_templates', shiftTemplates),
        ('cache_shift_exceptions', shiftExceptions),
        ('cache_task_handoffs', taskHandoffs),
        ('cache_trip_participants', tripParticipants),
        ('cache_trip_memories', tripMemories),
      ];

  // --- 增量同步游标持久化 ---

  void _loadSyncCursor(SharedPreferences prefs) {
    final raw = _prefsFor(prefs).getString(_kSyncCursorPrefsKey);
    if (raw == null || raw.isEmpty) {
      _syncCursor = <String, int>{};
      return;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _syncCursor = <String, int>{};
        return;
      }
      final restored = <String, int>{};
      decoded.forEach((k, v) {
        if (v is num && v.isFinite && v.toInt() >= 0) {
          restored[k.toString()] = v.toInt();
        }
      });
      _syncCursor = restored;
    } catch (_) {
      // 游标损坏：丢弃并回退到全量重建，不让启动崩。
      _syncCursor = <String, int>{};
    }
  }

  Future<void> _saveSyncCursor(SharedPreferences prefs) async {
    await _prefsFor(prefs)
        .setString(_kSyncCursorPrefsKey, jsonEncode(_syncCursor));
  }

  /// 串行化游标持久化：并发资源完成不会互相覆盖（每次排队写入在执行时编码实时
  /// `_syncCursor`，因此最后一次写入包含所有已完成资源的游标）。
  Future<void> _persistCursorChain = Future<void>.value();

  Future<void> _persistSyncCursorSerialized([SharedPreferences? prefs]) async {
    final next = _persistCursorChain.then((_) async {
      final p = prefs ?? await SharedPreferences.getInstance();
      await _saveSyncCursor(p);
    });
    _persistCursorChain = next.catchError((Object e) {
      debugPrint('保存同步游标失败：$e');
    });
    await _persistCursorChain;
  }

  /// 切换连接/账号前的影响预览（不修改任何状态、配置、队列或缓存）。
  ///
  /// 统计本机仍待同步的数据：发件箱待发/失败、聊天待发队列（含带本机图片的条目）、
  /// 本机待核对支付通知（`paymentReviews`，全部为待人工处理项）。
  Future<ConnectionSwitchPreview> previewConnectionSwitch({
    required String url,
    required String key,
  }) async {
    final targetUrl = AccountScope.normalizeServerUrl(url);
    final currentUrl = AccountScope.normalizeServerUrl(serverUrl);
    final targetKey = key.trim();
    final sameConfig = targetUrl == currentUrl && targetKey == apiKey.trim();
    final isLogout = targetUrl == currentUrl && targetKey.isEmpty;

    // 聊天待发队列：成员已知时直接读该成员自己的队列（不改 AppState 当前队列引用）。
    FamilyChatQueue? queue;
    final memberId = currentMember?['id']?.toString().trim() ?? '';
    final knownMember = memberId.isNotEmpty ? memberId : _accountMemberId;
    if (knownMember.isNotEmpty) {
      try {
        queue = await FamilyChatQueue.load(
          FamilyChatQueue.normalizeInstance(serverUrl),
          knownMember,
        );
      } catch (_) {
        queue = null;
      }
    }
    queue ??= _chatQueue;
    final chatEntries = queue?.entries ?? const <FamilyChatPending>[];
    final chatImages = chatEntries
        .where(
          (e) =>
              (e.localMediaPath?.trim().isNotEmpty ?? false) ||
              ((e.attachmentId?.trim().isNotEmpty ?? false) &&
                  (e.imageUrl?.trim().isEmpty ?? true)),
        )
        .length;

    return ConnectionSwitchPreview(
      outboxPending: outbox.pendingCount,
      outboxFailed: outbox.failedCount,
      chatPending: chatEntries.length,
      chatImages: chatImages,
      paymentInboxPending: paymentReviews.length,
      sameConfig: sameConfig,
      isLogout: isLogout,
    );
  }

  /// 保存/切换服务器连接与账号（P0-A §3.2.3）。
  ///
  /// - 配置未变化：只持久化并通知，不清任何数据；
  /// - 配置变化/退出登录：若本机仍有待同步数据且 [confirmed] 非 true，抛出
  ///   [ConnectionSwitchPendingException]（携带预览），不改任何状态；
  /// - 确认后：旧账号的缓存/队列留在各自的分区（不删除、不发给新地址），内存账号态
  ///   重置为空，发件箱绑定空占位，直到新账号 `/api/me` 确认归属后再挂载对应分区。
  Future<void> saveConnection({
    required String url,
    required String key,
    bool confirmed = false,
  }) async {
    final nextUrl = url.trim();
    final nextKey = key.trim();
    final preview = await previewConnectionSwitch(url: nextUrl, key: nextKey);
    final prefs = await SharedPreferences.getInstance();

    if (preview.sameConfig) {
      serverUrl = nextUrl;
      apiKey = nextKey;
      await prefs.setString('server_url', serverUrl);
      await prefs.setString('api_key', apiKey);
      notifyListeners();
      return;
    }

    if (preview.hasPending && !confirmed) {
      throw ConnectionSwitchPendingException(preview);
    }

    final oldUrl = serverUrl;
    final oldScopeKey = accountScopeKey;

    // F2：连接切到新入口 / 新密钥后，不再沿用该入口旧账号的「最近确认」身份。
    // 否则在 /api/me 确认新身份前进程被杀并重启，下一次冷启动会把旧 remembered
    // identity 当作已确认身份，从而借旧分区自动 flush / 把新分享错归旧账号。
    // 确认成功后由 /api/me 的 rememberConfirmed 重新写入；离线首启在确认前保持
    // confirmedIdentity == null（只读不写、不消费分享），确认后自动恢复。
    await AccountScope.forgetConfirmedFor(prefs, nextUrl);

    // 会话代次自增：切换前发出的网络回包在写内存/写盘前一律丢弃（旧请求晚回）。
    _sessionGen++;
    _scheduler?.advanceEpoch(_sessionGen);
    _messagesRefreshSeq++;
    _briefingSeq++;

    // 旧版未分区数据（scopeId 为空时读写的全局 key）不直接删除：封存保留并登记恢复入口。
    final legacyKeys = AccountScope.discoverLegacyAccountKeys(prefs);
    if (legacyKeys.isNotEmpty) {
      await AccountScope.sealLegacyKeys(
        prefs,
        baseKeys: legacyKeys,
        reason: 'account_switch',
        scopeKey: oldScopeKey,
      );
    }

    if (nextKey.isEmpty) {
      // 退出登录：去掉该入口的「最近确认」记录；分区数据本身保留，之后可原样找回。
      await AccountScope.forgetConfirmedFor(prefs, oldUrl);
    }

    // 重置内存中的账号态（设备全局设置如主题/字号/地区保持不动）。
    _resetAccountMemory();
    accountScopeKey = '';
    confirmedIdentity = null;
    serverInstance = null;
    _accountMemberId = '';
    // 发件箱：绑定空占位（不展示、不发送、不写盘、不覆盖旧分区队列）。
    outbox.bindEmpty();

    serverUrl = nextUrl;
    apiKey = nextKey;
    await prefs.setString('server_url', serverUrl);
    await prefs.setString('api_key', apiKey);
    // 旧账号的权限版本 watcher 只释放当前实例；各账号基线按「入口+成员」分别保存，
    // 不调用 clearAllScopes（旧账号回来时基线仍在，不会误触发清理）。
    _disposePermWatcher();
    _regionAutoRefreshKey = null;
    try {
      await NativeBridge.setReminders([]);
    } catch (_) {}
    LifeOsApiClient.resetPages();
    notifyListeners();
  }

  /// 清空内存中的账号业务数据（不删除任何已存储的分区 key，不动设备全局设置）。
  void _resetAccountMemory() {
    briefing = null;
    adminFamilyTx = null;
    memberSettings = null;
    currentMember = null;
    latestMonthlyInsight = null;
    paymentReviews = <Map<String, dynamic>>[];
    _paymentReviewSyncSeq++;
    lastReconcileSnapshot = null;
    lastReconcileSnapshotAt = null;
    _reconcileSnapshotMemberId = '';
    _reconcileSnapshotSessionGen = -1;
    recycleItems = <Map<String, dynamic>>[];
    todos = [];
    goals = [];
    inbox = [];
    transactions = [];
    metrics = [];
    subscriptions = [];
    certificates = [];
    trips = [];
    assets = [];
    reports = [];
    messages = [];
    courses = [];
    exams = [];
    budgets = [];
    familyMembers = [];
    wishlist = [];
    events = [];
    shopping = [];
    chores = [];
    grades = [];
    medications = [];
    packages = [];
    pickupCards = [];
    pantryItems = [];
    recipes = [];
    mealPlans = [];
    ingredientAliases = [];
    recurringRules = [];
    familyPhotos = [];
    focusSessions = [];
    homework = [];
    shiftTemplates = [];
    shiftExceptions = [];
    taskHandoffs = [];
    tripParticipants = [];
    tripMemories = [];
    _syncCursor = <String, int>{};
    serverCapabilities = null;
    serverTripsPermVersion = null;
    _batchUnsupportedInstance = null;
    _batchPullFailedInstance = null;
    lastSyncTransport = null;
    deferredResources = <String>{};
    _resourceDiag.clear();
    localDeltaStatus = <String, String>{};
    lastLocalDeltaResult = null;
    _forceRebuildResources.clear();
    _completedPageResources.clear();
    _syncTaskStates.clear();
    _scheduler?.advanceEpoch(_sessionGen);
    lastSyncTime = null;
    lastSyncedAt = null;
    lastError = null;
    syncErrors = <String, String>{};
    messagesRefreshFailed = false;
    messagesRefreshError = null;
    lastMessagesSyncedAt = null;
    _messageTombstones = <String, Map<String, dynamic>>{};
    _messagesRefreshAgain = false;
    _messagesRefreshSeq++;
    _briefingSeq++;
    _regionAutoRefreshKey = null;
    _localSendOrder.clear();
    _chatInFlight.clear();
    _chatCancelled.clear();
    _pinsInFlight.clear();
    _chatSendFutures.clear();
    _chatSummaryTodoIds.clear();
    _chatQueue = null;
    _chatQueueScope = '';
    pendingOfflineBillImportCount = 0;
    offlineBillImportSummary = const OfflineBillImportSummary();
    _disposePermWatcher();
  }

  /// 打开指定账号分区：重置内存账号态并从该分区的 prefs / 本地库 / 聊天队列恢复数据。
  /// 不删除任何旧分区数据；会话代次自增使在途旧请求晚回全部失效。
  Future<void> _switchToScope(
    String scopeKey, {
    ConfirmedIdentity? identity,
  }) async {
    accountScopeKey = scopeKey;
    confirmedIdentity = identity;
    if (identity != null) {
      serverInstance = identity.instanceId;
      _accountMemberId = identity.memberId;
    }
    _resetAccountMemory();
    _sessionGen++;
    _scheduler?.advanceEpoch(_sessionGen);
    final prefs = await SharedPreferences.getInstance();
    final scoped = _prefsFor(prefs);
    lastSyncTime = scoped.getString('last_sync_time');
    final cachedId = scoped.getString('cache_member_id');
    if (cachedId != null && cachedId.isNotEmpty) {
      latestMonthlyInsight = _decodeJsonMap(
        scoped.getString('insight_$cachedId'),
      );
    }
    _loadSyncCursor(prefs);
    _loadBatchUnsupported(prefs);
    _loadCache(prefs);
    outbox.attach(prefs, storageKey: scoped.key(kOutboxPrefsKey));
    await loadOfflineBillImportCount();
    await _loadLocalDbFirst();
    try {
      await _ensureChatQueue();
    } catch (e) {
      debugPrint('恢复家庭聊天待发队列失败：$e');
    }
    try {
      await _restorePaymentReviewCache();
    } catch (_) {}
    notifyListeners();
  }

  static Map<String, dynamic>? _decodeJsonMap(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  Future<void> selectRegion(
    RegionOption next, {
    bool refreshBriefing = true,
  }) async {
    // 只带坐标的定位结果（例如地区选择面板里点「使用当前定位」直接回传的选项）先补全省/市/区；
    // 已含省或市字段的地区（手动选择 / 已解析过的定位）原样返回，不会重复请求。
    next = await _resolveGeoRegion(next);
    final hasGeo = _validCoord(next.lat, next.lng);
    final prevWeatherCity = regionWeatherCity(region);
    final changed =
        next.label != region.label ||
        next.province != region.province ||
        next.cityQuery != region.cityQuery ||
        next.district != region.district ||
        _coordKey(next.lat) != _coordKey(region.lat) ||
        _coordKey(next.lng) != _coordKey(region.lng);
    region = next;
    final weatherCity = regionWeatherCity(next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('region_label', next.label);
    await prefs.setString('region_province', next.province);
    await prefs.setString('region_city', next.cityQuery);
    await prefs.setString('region_district', next.district);
    await prefs.setString('region_province_code', next.provinceCode);
    await prefs.setString('region_city_code', next.cityCode);
    await prefs.setString('region_district_code', next.districtCode);
    // 定位坐标只保存在本机（不上传服务器）：有则写入，手动选地区（无坐标）则清掉旧坐标，避免串用。
    if (hasGeo) {
      await prefs.setDouble('region_lat', next.lat!);
      await prefs.setDouble('region_lng', next.lng!);
    } else {
      await prefs.remove('region_lat');
      await prefs.remove('region_lng');
    }
    if (changed) {
      // 切换地区后旧地区的简报（天气/油价/热点）不再属于当前地区，先清掉避免“换个标题继续显示旧价格”
      briefing = null;
      await _prefsFor(prefs).remove('cache_briefing');
    }
    notifyListeners();
    // 地区变化或 weather_city 需要更新时同步服务端（内部吞掉所有失败，绝不阻断切换与简报刷新）。
    final remoteWeatherCity = memberSettings?['weather_city']?.toString() ?? '';
    if (changed ||
        weatherCity != prevWeatherCity ||
        remoteWeatherCity != weatherCity) {
      await _syncWeatherCity();
    }
    if (refreshBriefing && isConfigured) {
      await generateBriefingForCurrentRegion();
    }
  }

  /// 仅供测试注入：替换系统定位调用，便于在桌面 / CI 上验证「定位 → 逆地理编码 → 同步」
  /// 整条链路；生产环境保持为 null，走 [LocationService.requestLocation]。
  @visibleForTesting
  Future<GeoFix> Function()? debugLocationFetcher;

  /// 「使用当前定位」：运行时申请定位权限并取一次真实坐标，成功后把地区切到当前位置
  /// （selectRegion 内会先调用服务端逆地理编码补全省/市/区，如 成都（四川）/成都/四川/简阳；
  /// 未配置服务器或逆地理编码失败时，退回定位服务给的 label，同时保留 lat/lng）。
  /// 成功返回 null；失败返回给用户看的中文提示（不抛异常）。界面刷新由 [selectRegion] 里的 notifyListeners 负责。
  /// 坐标为真实经纬度：本地持久化并随天气请求发给 Open-Meteo，不写入服务器；
  /// 服务端只同步解析出的城市名（member_settings.weather_city，见 [_syncWeatherCity]）。
  Future<String?> useCurrentLocation({bool refreshBriefing = false}) async {
    final GeoFix fix;
    final fetcher = debugLocationFetcher;
    try {
      fix = fetcher != null
          ? await fetcher()
          : await const LocationService().requestLocation();
    } on LocationException catch (e) {
      return e.userMessage;
    } catch (_) {
      return '定位失败，请稍后重试';
    }
    final label = fix.label.trim().isEmpty ? '当前位置' : fix.label.trim();
    // 先用定位服务给的 label 兜底；selectRegion 里统一尝试逆地理编码，成功则替换为省市区。
    final next = regionFromGeo(
      lat: fix.latitude,
      lng: fix.longitude,
      fallbackLabel: label,
    );
    try {
      await selectRegion(next, refreshBriefing: refreshBriefing);
    } catch (_) {
      // 地区已切换并持久化；仅简报刷新失败（网络/服务端）时提示，不回滚已定位到的地区。
      return '已定位到${region.label}，但简报刷新失败，请稍后重试';
    }
    return null;
  }

  /// 把纯坐标的定位地区补全为「省 / 市 / 区」结构。
  /// - 无有效坐标、或已带省/市字段（手动选择 / 已解析过的定位）：原样返回；
  /// - 未配置服务器：不联网，直接用定位 label 兜底；
  /// - 已配置：调用 `/api/geo/reverse`，失败（非 2xx / 超时 / 网络异常 / ok=false）时回退到 label，
  ///   不阻断地区切换；成功后由 [regionFromGeo] 生成展示名、cityQuery 与省市区字段。
  Future<RegionOption> _resolveGeoRegion(RegionOption next) async {
    final hasGeo = _validCoord(next.lat, next.lng);
    final hasName =
        next.province.trim().isNotEmpty || next.cityQuery.trim().isNotEmpty;
    if (!hasGeo || hasName) return next;
    final fallbackLabel = next.label.trim().isEmpty
        ? '当前位置'
        : next.label.trim();
    RegionOption fallback() => regionFromGeo(
      lat: next.lat!,
      lng: next.lng!,
      fallbackLabel: fallbackLabel,
    );
    if (!isConfigured) return fallback();
    try {
      final res = await client.reverseGeocode(
        latitude: next.lat!,
        longitude: next.lng!,
      );
      if (res['ok'] == false) return fallback();
      return regionFromGeo(
        lat: next.lat!,
        lng: next.lng!,
        fallbackLabel: fallbackLabel,
        province: _geoString(res['province']),
        city: _geoString(res['city']),
        district: _geoString(res['district']),
        resolvedLabel: _geoString(res['label']),
      );
    } catch (e) {
      debugPrint('逆地理编码失败，回退到定位地名：$e');
      return fallback();
    }
  }

  static String _geoString(dynamic v) => v == null ? '' : v.toString();

  /// 把当前地区同步到服务端 member_settings（weather_city / weather_province /
  /// weather_district），供定时简报、AI 助手地区上下文、油价等复用；同时更新本地
  /// memberSettings 缓存。旧服务端不认识的新列会被忽略，不会报错。
  /// 返回是否同步成功（失败只打日志、绝不抛出）。
  Future<bool> _syncWeatherCity() async {
    if (!isConfigured) return false;
    final city = regionWeatherCity(region);
    if (city.isEmpty) return false;
    final payload = <String, dynamic>{
      'weather_city': city,
      'weather_province': region.province.trim(),
      'weather_district': region.district.trim(),
    };
    try {
      await client.upsertResource('member-settings', payload);
      memberSettings = {...?memberSettings, ...payload};
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('同步地区天气城市失败：$e');
      return false;
    }
  }

  static bool _validCoord(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    if (!lat.isFinite || !lng.isFinite) return false;
    return lat >= -90 && lat <= 90 && lng >= -180 && lng <= 180;
  }

  /// 坐标比较与天气缓存 key 同样的千分之一度粒度（约 100m），避免 GPS 抖动导致每次都被当作切换地区。
  static String? _coordKey(double? v) {
    if (v == null || !v.isFinite) return null;
    return v.toStringAsFixed(3);
  }

  static double? _readPrefsDouble(SharedPreferences prefs, String key) {
    final raw = prefs.get(key);
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw);
    return null;
  }

  static List<String>? _readPrefsStringList(
    SharedPreferences prefs,
    String key,
  ) {
    final raw = prefs.get(key);
    if (raw is List) return raw.map((e) => e.toString()).toList();
    if (raw is String) {
      final t = raw.trim();
      if (t.isEmpty) return null;
      if (t.startsWith('[')) {
        try {
          final decoded = jsonDecode(t);
          if (decoded is List) return decoded.map((e) => e.toString()).toList();
        } catch (_) {}
      }
      return <String>[raw];
    }
    return null;
  }

  int _briefingSeq = 0;

  /// 简报地区自愈的防循环 key：`YYYY-MM-DD|地区label`，同一 key 只自动重新生成一次。
  String? _regionAutoRefreshKey;

  static String _dayKey(DateTime t) =>
      '${t.year.toString().padLeft(4, '0')}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';

  /// 检查 syncAll 新拿到的简报 `region_used` 是否与本地当前地区明显不一致。
  /// 服务端未返回该字段、地区为空或一致、同一「日期|地区」已经自动刷新过 → false；
  /// 需要刷新时立即记下 key 并返回 true（由 syncAll 在 finally 之后异步触发）。
  bool _claimRegionAutoRefresh(Map<String, dynamic> briefRes) {
    final b = briefing;
    if (b == null) return false;
    final raw = b['region_used'] ?? briefRes['region_used'];
    if (raw is! Map) return false;
    final used = raw.map((k, v) => MapEntry(k.toString(), v));
    if (!briefingRegionMismatch(region, used)) return false;
    // 服务端 weather_city 也还是旧值：交给 init 的「同步 weather_city → 重生成简报」
    // 统一处理，避免启动时连发两次付费的简报生成请求。
    final localCity = regionWeatherCity(region);
    final remoteCity = memberSettings?['weather_city']?.toString().trim() ?? '';
    if (localCity.isNotEmpty && remoteCity != localCity) return false;
    final key = '${_dayKey(DateTime.now())}|${region.label}';
    if (_regionAutoRefreshKey == key) return false;
    _regionAutoRefreshKey = key;
    return true;
  }

  Future<void> setShowAiDeals(bool value) async {
    showAiDeals = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('show_ai_deals', value);
    notifyListeners();
  }

  Future<void> setEnableMetricsTracking(bool value) async {
    enableMetricsTracking = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('enable_metrics_tracking', value);
    notifyListeners();
  }

  Future<void> setTheme({String? nextThemeKey, bool? nextDarkMode}) async {
    final prefs = await SharedPreferences.getInstance();
    if (nextThemeKey != null) {
      themeKey = nextThemeKey;
      await prefs.setString('theme_key', themeKey);
    }
    if (nextDarkMode != null) {
      darkMode = nextDarkMode;
      await prefs.setBool('dark_mode', darkMode);
    }
    // v2.1 P1-B §8 D：主题/深色属于全局外观，根部壳按版本号重建。
    if (nextThemeKey != null || nextDarkMode != null) _notifyGlobalUi();
    notifyListeners();
    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'theme': '$themeKey:${darkMode ? 'dark' : 'light'}',
      });
    }
  }

  Future<void> setShowAdminFamilyLedger(bool value) async {
    showAdminFamilyLedger = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('show_admin_family_ledger', value);
    if (!value) {
      adminFamilyTx = null;
    } else if (isConfigured && isAdmin) {
      adminFamilyTx = await client.getAdminFamilyTransactions();
    }
    notifyListeners();
  }

  /// 只读探测服务器地址（P0-A §3.2.1）：不带 API Key、不保存配置、不改任何状态。
  Future<ConnectionProbeResult> probeServer(String url) =>
      ConnectionProbe.probe(url.trim(), timeout: const Duration(seconds: 6));

  /// 「保存并测试」里的测试连接：只读探测当前 [serverUrl]（不带 Key、不调用 `/api/me`、
  /// 不修改 `currentMember`/配置/队列）。密钥是否有效由随后的 `syncAll()` 验证。
  Future<String> testConnection() async {
    final res = await probeServer(serverUrl);
    if (!res.ok) {
      final msg = res.message.startsWith('连接失败')
          ? res.message
          : '连接失败：${res.message}';
      throw StateError(msg);
    }
    final version = res.version ?? '未知';
    return '连接成功（服务 v$version，耗时 ${res.elapsedMs} ms；仅检测地址，未验证密钥）';
  }

  /// v2.5.2：修改当前成员自定义名称与头像，立即更新本地成员列表并触发同步。
  Future<Map<String, dynamic>> updateMyProfile({
    String? name,
    String? avatarBase64,
    String? avatarMime,
    bool clearAvatar = false,
  }) async {
    final res = await client.updateMyProfile(
      name: name,
      avatarBase64: avatarBase64,
      avatarMime: avatarMime,
      clearAvatar: clearAvatar,
    );
    final updated = res['member'];
    if (updated is Map) {
      final m = Map<String, dynamic>.from(updated);
      currentMember = m;
      final myId = m['id']?.toString();
      if (myId != null && myId.isNotEmpty) {
        familyMembers = familyMembers.map((e) {
          if (e['id']?.toString() == myId) {
            return <String, dynamic>{...e, ...m};
          }
          return e;
        }).toList();
      }
      notifyListeners();
    }
    return res;
  }

  // ===== 刷新状态（P0-B §4.2 / P0-C §5.2） =====

  /// 同步已持续 ≥1.5 秒（「更新中，已等待 X 秒」提示阈值）。
  bool get isSyncSlow {
    final started = syncStartedAt;
    if (!isSyncing || started == null) return false;
    return DateTime.now().difference(started) >=
        const Duration(milliseconds: 1500);
  }

  /// 同步已持续 ≥5 秒，或慢同步且已有资源失败：当前界面可能还是上次数据。
  bool get dataMaybeStale {
    final started = syncStartedAt;
    if (!isSyncing || started == null) return false;
    if (DateTime.now().difference(started) >= const Duration(seconds: 5)) {
      return true;
    }
    return isSyncSlow && syncErrors.isNotEmpty;
  }

  /// 最近一次同步失败的资源名列表（不含已恢复的资源）。
  List<String> get failedResources => syncErrors.keys.toList();

  /// 资源名 → 界面展示名。
  String resourceDisplayName(String resource) {
    switch (resource) {
      case 'todos':
        return '待办';
      case 'goals':
        return '目标';
      case 'inbox':
        return '收件箱';
      case 'transactions':
        return '账本';
      case 'metrics':
        return '作息';
      case 'subscriptions':
        return '订阅';
      case 'certificates':
        return '证件';
      case 'trips':
        return '足迹';
      case 'assets':
        return '资产';
      case 'reports':
        return '报告';
      case 'messages':
      case 'family_messages':
        return '家庭聊天';
      case 'courses':
        return '课程';
      case 'exams':
        return '考试';
      case 'budgets':
        return '预算';
      case 'wishlist':
        return '心愿单';
      case 'events':
        return '日程';
      case 'shopping':
        return '购物清单';
      case 'chores':
        return '家务';
      case 'grades':
        return '成绩';
      case 'medications':
        return '用药';
      case 'packages':
        return '包裹';
      case 'pantry-items':
        return '冰箱库存';
      case 'recipes':
        return '菜谱';
      case 'meal-plans':
        return '餐单';
      case 'ingredient-aliases':
        return '食材别名';
      case 'member-settings':
        return '成员设置';
      case 'recurring-rules':
        return '周期账';
      case 'family-photos':
        return '家庭相册';
      case 'focus-sessions':
        return '专注记录';
      case 'homework':
        return '作业';
      case 'shift-templates':
      case 'shift-exceptions':
        return '排班';
      case 'task-handoffs':
        return '家庭交接';
      case 'trip-participants':
        return '同行人';
      case 'trip-memories':
        return '足迹回忆';
      case 'family-members':
        return '家庭成员';
      case 'admin-family-transactions':
        return '家庭账单';
      default:
        return resource;
    }
  }

  /// 重试最近一次同步失败的资源（只重新请求失败项，不触发整轮全量同步）。
  Future<void> retryFailedResources() async {
    if (!isConfigured) return;
    final failed = failedResources
        .where(
          (r) =>
              r == 'family-members' ||
              r == 'member-settings' ||
              _listForResource(r) != null,
        )
        .toList(growable: false);
    if (failed.isEmpty) return;
    final op = OperationTraceStore.instance.begin('retry_failed');
    op.mark('queue');
    try {
      await Future.wait([for (final r in failed) syncResource(r)]);
      op.mark('merge');
      final stillFailed = failed.where(syncErrors.containsKey).toList();
      op.mark('notify');
      op.finish(
        status: stillFailed.isEmpty ? 'ok' : 'failed',
        errorCode: stillFailed.isEmpty
            ? null
            : sanitizeSyncErrorText(syncErrors[stillFailed.first] ?? ''),
      );
    } catch (e) {
      op.fail(errorCode: sanitizeSyncError(e));
      rethrow;
    }
  }

  // ===== 同步：按资源增量（after_seq 游标分页）+ 分页合并 + 失败隔离 =====

  /// 各资源的同步批次（与原全量同步分批一致：每批 ≤4 个请求，避免高延迟隧道拥塞）。
  static const List<List<String>> _syncBatches = [
    ['todos', 'goals', 'transactions', 'inbox'],
    ['metrics', 'subscriptions', 'certificates', 'trips'],
    ['assets', 'reports', 'messages', 'courses'],
    ['exams', 'budgets', 'wishlist', 'events'],
    ['shopping', 'chores', 'grades', 'medications'],
    ['packages', 'pantry-items', 'recipes', 'meal-plans'],
    ['ingredient-aliases', 'member-settings'],
    ['recurring-rules', 'family-photos', 'focus-sessions'],
    ['homework', 'shift-templates', 'shift-exceptions'],
    ['task-handoffs', 'trip-participants', 'trip-memories'],
  ];

  /// 本地列表字段映射（null 表示该资源没有本地列表，如 member-settings）。
  List<Map<String, dynamic>>? _listForResource(String resource) {
    switch (resource) {
      case 'todos':
        return todos;
      case 'goals':
        return goals;
      case 'inbox':
        return inbox;
      case 'transactions':
        return transactions;
      case 'metrics':
        return metrics;
      case 'subscriptions':
        return subscriptions;
      case 'certificates':
        return certificates;
      case 'trips':
        return trips;
      case 'assets':
        return assets;
      case 'reports':
        return reports;
      case 'messages':
        return messages;
      case 'courses':
        return courses;
      case 'exams':
        return exams;
      case 'budgets':
        return budgets;
      case 'wishlist':
        return wishlist;
      case 'events':
        return events;
      case 'shopping':
        return shopping;
      case 'chores':
        return chores;
      case 'grades':
        return grades;
      case 'medications':
        return medications;
      case 'packages':
        return packages;
      case 'pantry-items':
        return pantryItems;
      case 'recipes':
        return recipes;
      case 'meal-plans':
        return mealPlans;
      case 'ingredient-aliases':
        return ingredientAliases;
      case 'recurring-rules':
        return recurringRules;
      case 'family-photos':
        return familyPhotos;
      case 'focus-sessions':
        return focusSessions;
      case 'homework':
        return homework;
      case 'shift-templates':
        return shiftTemplates;
      case 'shift-exceptions':
        return shiftExceptions;
      case 'task-handoffs':
        return taskHandoffs;
      case 'trip-participants':
        return tripParticipants;
      case 'trip-memories':
        return tripMemories;
      default:
        return null;
    }
  }

  /// 行的本地主键：metrics 为 `owner|date`（或服务端返回的 id），member-settings 为 owner_id。
  static String _rowKeyOf(String resource, Map<String, dynamic> row) {
    if (resource == 'member-settings') {
      return (row['owner_id'] ?? row['id'] ?? 'me').toString();
    }
    if (resource == 'metrics') {
      final id = row['id']?.toString() ?? '';
      if (id.isNotEmpty) return id;
      return '${row['owner_id'] ?? ''}|${row['metric_date'] ?? ''}';
    }
    if (resource == 'trip-participants') {
      return '${row['trip_id'] ?? ''}|${row['member_id'] ?? ''}';
    }
    return (row['id'] ?? '').toString();
  }

  /// 把服务端单行（或 null=已删除）落到本地对应位置并通知界面。
  void _applyServerRow(String resource, String id, Map<String, dynamic>? row) {
    _bumpDataChangeTick();
    if (resource == 'member-settings') {
      if (row != null) memberSettings = row;
      notifyListeners();
      return;
    }
    final list = _listForResource(resource);
    if (list == null) return;
    final deleted = row == null || row['deleted_at'] != null;
    final key = row != null ? _rowKeyOf(resource, row) : id;
    final idx = list.indexWhere(
      (e) => _rowKeyOf(resource, e) == key || e['id']?.toString() == id,
    );
    if (idx >= 0) {
      if (deleted) {
        list.removeAt(idx);
      } else {
        list[idx] = Map<String, dynamic>.from(row);
      }
    } else if (!deleted) {
      list.insert(0, Map<String, dynamic>.from(row));
    }
    notifyListeners();
  }

  /// 把一页/多页增量行合并进本地列表：同主键覆盖、deleted_at 非空则移除、新行保留原有顺序追加。
  /// [replace] 为 true 时忽略本地旧行，仅用服务端返回的行重建（全量/强制同步、旧协议回退）。
  ///
  /// 无论哪种模式，outbox 里尚未送达（pending）或 4xx 失败（failed）的本地写都优先：
  /// 对应主键的服务端旧行不会覆盖本地乐观值，全量重建时这些本地行也会保留。
  List<Map<String, dynamic>> _mergeServerRows(
    String resource,
    List<Map<String, dynamic>> fetched, {
    bool replace = false,
  }) {
    final pendingUpserts = <String>{};
    final pendingDeletes = <String>{};
    for (final entry in outbox.entries) {
      if (entry.resource != resource) continue;
      if (entry.isDelete) {
        pendingDeletes.add(entry.id);
      } else {
        pendingUpserts.add(entry.id);
      }
    }
    final local = resource == 'member-settings'
        ? <Map<String, dynamic>>[?memberSettings]
        : (_listForResource(resource) ?? const <Map<String, dynamic>>[]);
    final merged = <String, Map<String, dynamic>>{};
    for (final row in local) {
      final key = _rowKeyOf(resource, row);
      if (replace && !pendingUpserts.contains(key)) continue;
      merged[key] = row;
    }
    for (final row in fetched) {
      final key = _rowKeyOf(resource, row);
      // 本地还有未送达的写（含 failed 待重试）：服务端当前值可能落后，不覆盖本地。
      if (pendingUpserts.contains(key) || pendingDeletes.contains(key))
        continue;
      if (row['deleted_at'] != null) {
        merged.remove(key);
      } else {
        merged[key] = row;
      }
    }
    return merged.values.toList();
  }

  /// 落库服务端 member-settings 的主题/场景/字号/学期/兴趣标签（与原 syncAll 逻辑一致）。
  Future<void> _applyRemoteMemberSettings(
    Map<String, dynamic>? settings,
  ) async {
    if (settings == null) return;
    final remoteScene = settings['scene_mode']?.toString();
    final remoteScale = (settings['font_scale'] as num?)?.toDouble();
    final remoteTerm = settings['term_start_date']?.toString();
    final remoteTags = settings['interest_tags_json']?.toString();
    final remoteTheme = settings['theme']?.toString();
    final prefs = await SharedPreferences.getInstance();
    // v2.1 P1-B §8 D：仅当远端主题/深色/字号确实变化时递增全局外观版本号。
    var uiChanged = false;
    if (remoteTheme != null && remoteTheme.contains(':')) {
      final parts = remoteTheme.split(':');
      if (parts[0].isNotEmpty) {
        if (themeKey != parts[0]) uiChanged = true;
        themeKey = parts[0];
        await prefs.setString('theme_key', themeKey);
      }
      final nextDark = parts[1] == 'dark';
      if (darkMode != nextDark) uiChanged = true;
      darkMode = nextDark;
      await prefs.setBool('dark_mode', darkMode);
    }
    if (remoteScene != null && remoteScene.isNotEmpty) {
      sceneMode = remoteScene;
      await prefs.setString('scene_mode', sceneMode);
    }
    if (remoteScale != null && remoteScale >= 0.85 && remoteScale <= 1.5) {
      if (fontScale != remoteScale) uiChanged = true;
      fontScale = remoteScale;
      await prefs.setDouble('font_scale', fontScale);
    }
    if (remoteTerm != null && remoteTerm.length == 10) {
      termStartDate = remoteTerm;
      await prefs.setString('term_start_date', termStartDate);
    }
    if (remoteTags != null && remoteTags.isNotEmpty) {
      try {
        final parsed = (jsonDecode(remoteTags) as List<dynamic>)
            .map((e) => e.toString())
            .toList();
        customBriefingTopics = parsed;
        await prefs.setStringList('custom_briefing_topics', parsed);
      } catch (_) {}
    }
    if (uiChanged) _notifyGlobalUi();
  }

  Future<void> _assignResourceRows(
    String resource,
    List<Map<String, dynamic>> rows,
  ) async {
    _bumpDataChangeTick();
    switch (resource) {
      case 'todos':
        todos = rows;
        break;
      case 'goals':
        goals = rows;
        break;
      case 'inbox':
        inbox = rows;
        break;
      case 'transactions':
        transactions = rows;
        break;
      case 'metrics':
        metrics = rows;
        break;
      case 'subscriptions':
        subscriptions = rows;
        break;
      case 'certificates':
        certificates = rows;
        break;
      case 'trips':
        trips = rows;
        break;
      case 'assets':
        assets = rows;
        break;
      case 'reports':
        reports = rows;
        break;
      case 'messages':
        await _ensureChatQueue();
        await _applyServerMessageRows(rows);
        break;
      case 'courses':
        courses = rows;
        break;
      case 'exams':
        exams = rows;
        break;
      case 'budgets':
        budgets = rows;
        break;
      case 'member-settings':
        memberSettings = rows.isEmpty ? null : rows.first;
        await _applyRemoteMemberSettings(memberSettings);
        break;
      case 'wishlist':
        wishlist = rows;
        break;
      case 'events':
        events = rows;
        break;
      case 'shopping':
        shopping = rows;
        break;
      case 'chores':
        chores = rows;
        break;
      case 'grades':
        grades = rows;
        break;
      case 'medications':
        medications = rows;
        break;
      case 'packages':
        packages = rows;
        break;
      case 'pantry-items':
        pantryItems = rows;
        break;
      case 'recipes':
        recipes = rows;
        break;
      case 'meal-plans':
        mealPlans = rows;
        break;
      case 'ingredient-aliases':
        ingredientAliases = rows;
        break;
      case 'recurring-rules':
        recurringRules = rows;
        break;
      case 'family-photos':
        familyPhotos = rows;
        break;
      case 'focus-sessions':
        focusSessions = rows;
        break;
      case 'homework':
        homework = rows;
        break;
      case 'shift-templates':
        shiftTemplates = rows;
        break;
      case 'shift-exceptions':
        shiftExceptions = rows;
        break;
      case 'task-handoffs':
        taskHandoffs = rows;
        break;
      case 'trip-participants':
        tripParticipants = rows;
        break;
      case 'trip-memories':
        tripMemories = rows;
        break;
      default:
        break;
    }
  }

  /// 单资源增量同步：从本地游标 `after_seq` 起按页拉取直到 `has_more=false`，
  /// 合并进本地后把游标推进到「本批最大 change_seq」（或服务端 next_seq）。
  /// 任一页失败则保留旧游标、旧列表，只在 [syncErrors] 记错，不向上抛。
  ///
  /// v2.1：
  /// - 回包写入前核对会话代次，切换账号/分区后的旧响应直接丢弃；
  /// - 记录拉取起点的本地写代次：拉取期间该资源有新写入（乐观写/入队）时，
  ///   合并完成后再补拉一次（最多一次），避免「提交后晚于拉取起点的写」被旧游标跳过。
  Future<void> _syncOneResource(
    String resource, {
    bool force = false,
    String transport = SyncDiagTransport.legacy,
  }) async {
    final gen = _sessionGen;
    _syncTaskStates[resource] = SyncTaskState.running;
    _diagMarkAttempt(resource, transport: transport, gen: gen);
    try {
      var attempt = 0;
      while (true) {
        attempt++;
        final writeEpochAtStart = _resourceWriteEpoch[resource] ?? 0;
        // 没有可信游标（首次同步/游标损坏/强制全量）时服务端返回的是全量快照，应整表替换。
        final hadCursor = !force && (_syncCursor[resource] ?? 0) > 0;
        final oldCursor = _syncCursor[resource] ?? 0;
        var afterSeq = hadCursor ? oldCursor : 0;
        final fetched = <Map<String, dynamic>>[];
        int? lastRowSeq;
        int? lastNextSeq;
        var legacy = false;
        var guard = 0;
        while (true) {
          if (++guard > 1000) {
            throw StateError('$resource 增量分页超过 1000 页');
          }
          final res = await client.listResourceAfter(
            resource,
            afterSeq,
            limit: 500,
          );
          if (gen != _sessionGen) return;
          if (res['legacy'] == true) legacy = true;
          final rawItems = res['items'];
          final page = rawItems is List
              ? rawItems
                    .whereType<Map>()
                    .map((e) => Map<String, dynamic>.from(e))
                    .toList()
              : <Map<String, dynamic>>[];
          fetched.addAll(page);
          final rawNextSeq = res['next_seq'];
          if (rawNextSeq is num) lastNextSeq = rawNextSeq.toInt();
          for (final row in page) {
            final seq = row['change_seq'];
            if (seq is num) {
              final v = seq.toInt();
              if (lastRowSeq == null || v > lastRowSeq) lastRowSeq = v;
            }
          }
          if (res['has_more'] != true || page.isEmpty) break;
          final pageMax = lastRowSeq;
          if (pageMax == null || pageMax <= afterSeq) {
            throw StateError('$resource 增量分页未推进');
          }
          afterSeq = pageMax;
        }
        if (gen != _sessionGen) return;
        final replace = force || (!hadCursor && !legacy);
        if (resource == 'messages' && SyncToggles.instance.chatIncremental) {
          // P0-D §6.1：messages 走与聊天刷新相同的合并逻辑（保护待发气泡/墓碑），
          // 仅服务端确认且匹配的行才结算队列项；不再经由 _assignResourceRows 二次合并。
          await _applyChatSyncMerge(fetched, replace: replace);
          if (gen != _sessionGen) return;
          _bumpDataChangeTick();
        } else {
          final rows = _mergeServerRows(
            resource,
            fetched,
            // 旧协议（无 change_seq 游标）回退只做合并、不整表替换：与旧版「任一资源失败则
            // 保留全部缓存」兼容（sync_test：失败同步时旧服务端其他资源返回空 rows 仍保留旧行）。
            replace: replace,
          );
          await _assignResourceRows(resource, rows);
          if (gen != _sessionGen) return;
        }
        final newCursor = lastNextSeq ?? lastRowSeq ?? oldCursor;
        // 本地库事务增量（尽力而为；失败回退 prefs 不影响同步）。
        await _commitLocalDelta(
          resource,
          fetched,
          replace: replace,
          afterSeq: newCursor,
          upperBound: null,
          permVersion: serverTripsPermVersion,
        );
        if (gen != _sessionGen) return;
        // 先写资源缓存再推进游标：写缓存失败保留旧游标并记录错误。
        try {
          await _saveCache(resources: <String>{resource});
        } catch (e) {
          if (gen != _sessionGen) return;
          syncErrors[resource] = '缓存写入失败：$e';
          _syncTaskStates[resource] = SyncTaskState.failed;
          _diagMarkFailedCode(
            resource,
            'cache_write',
            transport: transport,
            gen: gen,
          );
          debugPrint('保存 $resource 缓存失败：$e');
          return;
        }
        if (gen != _sessionGen) return;
        _syncCursor[resource] = newCursor;
        await _persistSyncCursorSerialized();
        if (gen != _sessionGen) return;
        syncErrors.remove(resource);
        _syncTaskStates[resource] = SyncTaskState.done;
        _diagMarkSuccess(resource, transport: transport, gen: gen);
        if (attempt < 2 &&
            (_resourceWriteEpoch[resource] ?? 0) != writeEpochAtStart) {
          // 拉取期间本地又有新写入：用推进后的游标再拉一次该资源（最多补拉一次）。
          force = false;
          continue;
        }
        return;
      }
    } catch (e) {
      if (gen != _sessionGen) return;
      syncErrors[resource] = e.toString();
      _syncTaskStates[resource] = SyncTaskState.failed;
      _diagMarkFailed(resource, e, transport: transport, gen: gen);
      debugPrint('同步 $resource 失败：$e');
    }
  }

  Future<void> _syncFamilyMembers({
    String transport = SyncDiagTransport.legacy,
  }) async {
    final gen = _sessionGen;
    _diagMarkAttempt('family-members', transport: transport, gen: gen);
    try {
      final members = await client.listFamilyMembers();
      if (gen != _sessionGen) return;
      familyMembers = members;
      _bumpDataChangeTick();
      syncErrors.remove('family-members');
      _diagMarkSuccess('family-members', transport: transport, gen: gen);
      try {
        await _saveCache(resources: const <String>{'family-members'});
      } catch (e) {
        debugPrint('保存家庭成员缓存失败：$e');
      }
    } catch (e) {
      if (gen != _sessionGen) return;
      syncErrors['family-members'] = e.toString();
      _diagMarkFailed('family-members', e, transport: transport, gen: gen);
      debugPrint('同步成员列表失败：$e');
    }
  }

  /// 全量同步（单飞 + 有界补跑，P0-B §4.2）。
  ///
  /// - 已有一轮全量同步在跑：加入同一个在途 Future，并标记本轮结束后补跑一轮；
  /// - 链内最多跑 [_kMaxSyncAllRounds] 轮（首轮 + 有界补跑）：每轮开始清空补跑标记，
  ///   补跑期间再次到达的 `syncAll` 只并入正在运行的补跑轮，不会无限循环；
  /// - 所有加入的调用方都在补跑结束后才 complete（手动刷新不会静默丢失）。
  Future<void> syncAll() {
    final active = _syncAllFuture;
    if (active != null) {
      _syncFollowUpRequested = true;
      return active;
    }
    final op = OperationTraceStore.instance.begin('sync_all');
    return _startSyncAllChain(force: false, op: op);
  }

  /// 忽略本地游标、把所有资源按 after_seq=0 全量重建（游标损坏/服务端重置后修复用）。
  Future<void> syncAllForce() {
    final active = _syncAllFuture;
    if (active != null) {
      _syncFollowUpRequested = true;
      return active;
    }
    final op = OperationTraceStore.instance.begin('sync_force');
    return _startSyncAllChain(force: true, op: op);
  }

  /// 单条同步链最多轮数（首轮 + 有界补跑）。
  static const int _kMaxSyncAllRounds = 3;

  Future<void> _startSyncAllChain({required bool force, OperationHandle? op}) {
    late final Future<void> fut;
    fut = _runSyncAllRounds(force: force, op: op).whenComplete(() {
      if (identical(_syncAllFuture, fut)) _syncAllFuture = null;
    });
    _syncAllFuture = fut;
    return fut;
  }

  Future<void> _runSyncAllRounds({
    required bool force,
    OperationHandle? op,
  }) async {
    // 若此刻有单资源刷新链在跑：先等它结束（不抢占 isSyncing），再开始全量轮次。
    final direct = _directSyncFuture;
    if (direct != null) {
      try {
        await direct;
      } catch (_) {}
    }
    op?.mark('queue');
    final metricsStartedAt = DateTime.now();
    final metricsWatch = Stopwatch()..start();
    var round = 0;
    var nextForce = force;
    try {
      while (round < _kMaxSyncAllRounds) {
        round++;
        _syncFollowUpRequested = false;
        final genBefore = _sessionGen;
        await _syncAllImpl(force: nextForce, op: op);
        nextForce = false;
        var needRefreshTransactions = false;
        if (genBefore == _sessionGen) {
          await _reconcilePermVersions();
          if (syncErrors.isEmpty && isConfigured) {
            needRefreshTransactions =
                await _flushPendingOfflineBillImportsSilently();
            await syncDuplicateIgnores();
          }
        }
        if (needRefreshTransactions &&
            genBefore == _sessionGen &&
            isConfigured) {
          // 在外层统一执行一次交易刷新，避免上传尾部调用 syncResource 与本轮互等。
          await _runSyncResourceDirect('transactions');
        }
        // 单资源请求（syncResource）在当前轮结束后执行并完成各自的 Future（不静默丢弃）。
        await _drainQueuedResourceRequests();
        if (!_syncFollowUpRequested || round >= _kMaxSyncAllRounds) break;
        // 有新的全量同步请求到达（含切换账号后新账号的 syncAll 加入旧链）：补跑一轮（有界）。
      }
    } finally {
      metricsWatch.stop();
      _recordSyncMetrics(
        startedAt: metricsStartedAt,
        elapsed: metricsWatch.elapsed,
        rounds: round,
      );
      if (op != null && !op.isFinished) {
        op.mark('merge');
        op.mark('notify');
        final failedNames = syncErrors.keys.toList()..sort();
        op.finish(
          status: failedNames.isEmpty ? 'ok' : 'failed',
          errorCode: failedNames.isEmpty
              ? null
              : sanitizeSyncErrorText(syncErrors[failedNames.first] ?? ''),
        );
      }
    }
  }

  /// v2.2 §3.1：记录一轮同步链的脱敏指标（不含密钥/成员名/消息正文），并输出一行日志。
  void _recordSyncMetrics({
    required DateTime startedAt,
    required Duration elapsed,
    required int rounds,
  }) {
    if (!isConfigured) return;
    final failedNames = syncErrors.keys.toList()..sort();
    final failedCore = failedNames.where(_allSyncResourceSet.contains).length;
    final total = _allSyncResources.length;
    final ok = total - failedCore < 0 ? 0 : total - failedCore;
    final rawTransport = lastSyncTransport;
    final transport = rawTransport == 'batch'
        ? 'batch'
        : (_legacyTransportKind ??
              (rawTransport == 'legacy' ? 'legacy_batches' : 'none'));
    final limitedNames = failedNames
        .take(35)
        .map((n) => n.length > 35 ? n.substring(0, 35) : n)
        .toList(growable: false);
    final metrics = <String, dynamic>{
      'started_at': startedAt.toUtc().toIso8601String(),
      'duration_ms': elapsed.inMilliseconds,
      'transport': transport,
      'rounds': rounds,
      'resources_ok': ok,
      'resources_failed': failedCore,
      'deferred_count': deferredResources.length,
      'failed_resources': limitedNames,
      'outbox_flushed': _lastSyncOutboxFlushed,
      'batch_requests': _syncBatchRequestsThisRun,
      'locally_saved_resources': lastSavedCacheResources.length,
    };
    lastSyncMetrics = metrics;
    debugPrint('[sync-metrics] ${jsonEncode(metrics)}');
    if (!_disposed) {
      try {
        notifyListeners();
      } catch (_) {}
    }
  }

  /// 顺序执行排队的单资源刷新请求，并完成各自的 Completer。
  Future<void> _drainQueuedResourceRequests() async {
    while (_pendingResourceRequests.isNotEmpty) {
      final resource = _pendingResourceRequests.keys.first;
      final completer = _pendingResourceRequests.remove(resource)!;
      try {
        await _runSyncResourceDirect(resource);
        if (!completer.isCompleted) completer.complete();
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    }
  }

  // ===== v1.7 权限版本号监视 =====
  String get _permMemberId => (currentMember?['id'] ?? '').toString().trim();

  /// 确保 watcher 与当前「服务器 + 成员」匹配；切换账号/成员后重建。
  /// AppState 自身不建 Timer（轮询定时器在 main.dart），避免纯 Dart 测试残留 pending timer。
  PermVersionWatcher? _ensurePermWatcher() {
    final url = PermVersionWatcher.normalizeBaseUrl(serverUrl);
    final key = apiKey.trim();
    final memberId = _permMemberId;
    if (url.isEmpty || key.isEmpty || memberId.isEmpty) return null;
    final existing = _permWatcher;
    if (existing != null &&
        existing.baseUrl == url &&
        existing.memberId == memberId) {
      return existing;
    }
    existing?.dispose();
    final watcher = PermVersionWatcher(
      baseUrl: url,
      apiKey: key,
      memberId: memberId,
    );
    _permWatcher = watcher;
    return watcher;
  }

  void _disposePermWatcher() {
    _permWatcher?.dispose();
    _permWatcher = null;
    _permRefreshInFlight = false;
    permSyncPending = false;
    permVersionError = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _uiRevisionDisposed = true;
    uiRevision.dispose();
    _disposePermWatcher();
    final scheduler = _scheduler;
    _scheduler = null;
    if (scheduler != null) {
      unawaited(scheduler.dispose());
    }
    super.dispose();
  }

  /// 清掉所有可能带 trip 隐私的本地缓存（内存 + SharedPreferences）。
  /// 先清后拉：即使重拉失败旧隐私也不会继续展示；新基线不会落盘。
  Future<void> _clearPermScopedCaches() async {
    trips = <Map<String, dynamic>>[];
    tripParticipants = <Map<String, dynamic>>[];
    tripMemories = <Map<String, dynamic>>[];
    familyPhotos = <Map<String, dynamic>>[];
    reports = <Map<String, dynamic>>[];
    briefing = null;
    latestMonthlyInsight = null;
    final prefs = await SharedPreferences.getInstance();
    final scoped = _prefsFor(prefs);
    for (final k in const <String>[
      'cache_trips', 'cache_trip_participants', 'cache_trip_memories',
      'cache_family_photos', 'cache_reports', 'cache_briefing',
      // 旧 AI 回复里可能引用已改为私密的行程：清掉本地最近会话缓存（服务端会话仍可重新打开）。
      'ai_last_conv_id', 'ai_last_messages',
    ]) {
      await scoped.remove(k);
    }
    final meId = _permMemberId;
    if (meId.isNotEmpty) await scoped.remove('insight_$meId');
  }

  void _markPermError() {
    if (permVersionError != '权限更新中') {
      permVersionError = '权限更新中';
      notifyListeners();
    }
  }

  /// 全量同步成功后核对权限版本号；发现变化则清 trip 相关缓存并强制全量重拉。
  /// [prechecked] 为轮询已拿到的检查结果（复用，避免重复请求）。
  Future<void> _reconcilePermVersions({PermVersionCheck? prechecked}) async {
    if (_permRefreshInFlight || isSyncing) return;
    final watcher = _ensurePermWatcher();
    if (watcher == null) return;
    final PermVersionCheck result;
    try {
      result = prechecked ?? await watcher.check();
    } catch (e) {
      debugPrint('权限版本检查异常：$e');
      return;
    }
    if (result.isOffline) {
      _markPermError();
      return;
    }
    if (!result.isChanged) {
      if (permVersionError != null) {
        permVersionError = null;
        notifyListeners();
      }
      return;
    }
    _permRefreshInFlight = true;
    permSyncPending = true;
    permVersionError = null;
    notifyListeners();
    var applied = false;
    try {
      await _clearPermScopedCaches();
      // 与下一行判断之间不能有 await，保证原子。
      if (isSyncing) return;
      final beforeSyncedAt = lastSyncedAt;
      // 强制全量（force=true → replace=true、after_seq=0）；直接调 _syncAllImpl，
      // 避免在 markApplied 之前再次进入本方法。
      await _syncAllImpl(force: true);
      final didRun = lastSyncedAt != beforeSyncedAt;
      final failedScoped = _permScopedResources
          .where((r) => syncErrors.containsKey(r))
          .toList(growable: false);
      if (didRun && failedScoped.isEmpty) {
        await watcher.markApplied(result.latest);
        applied = true;
        debugPrint(
          '权限版本已更新（${result.rollback ? 'rollback' : 'bump'}）：${result.resources.join('、')}',
        );
      } else if (failedScoped.isNotEmpty) {
        debugPrint('权限变更后重拉未完成：${failedScoped.join('、')}');
      }
    } catch (e) {
      debugPrint('权限变更后清理/重拉失败：$e');
    } finally {
      _permRefreshInFlight = false;
      permSyncPending = false;
      if (!applied) permVersionError = '权限更新中';
      notifyListeners();
    }
  }

  /// 轮询入口（由 main.dart 的 5 分钟定时器与 resumed 观察者调用）：
  /// 到点才检查；[force] 无视间隔立即检查。发现变化时复用同一条「清缓存 + 强制全量
  /// 重拉 + markApplied」流程；失败不推进基线，下一次 tick 自动重试。
  Future<void> pollPermVersionsIfDue({bool force = false}) async {
    if (_permRefreshInFlight || isSyncing) return;
    final watcher = _ensurePermWatcher();
    if (watcher == null) return;
    final PermVersionCheck? result;
    try {
      result = await watcher.pollIfDue(force: force);
    } catch (e) {
      debugPrint('权限版本轮询异常：$e');
      return;
    }
    if (result == null) return;
    if (result.isOffline) {
      _markPermError();
      return;
    }
    if (result.isChanged) {
      // pollIfDue 不落盘也不改基线；直接复用这次检查结果走同一条刷新流程。
      await _reconcilePermVersions(prechecked: result);
    } else if (permVersionError != null) {
      permVersionError = null;
      notifyListeners();
    }
  }

  // ===== 同步单飞 / 排队 / 写代次状态（P0-B §4.2） =====

  /// 在途的全量同步链（含补跑轮）；并发 `syncAll` 共享同一 Future。
  Future<void>? _syncAllFuture;

  /// 本轮结束后是否需要再补跑一轮（由并发到达的 syncAll 置位）。
  bool _syncFollowUpRequested = false;

  /// 在途的单资源顺序刷新链（空闲时直接运行 syncResource 用）。
  Future<void>? _directSyncFuture;

  /// 正在排队等待执行的单资源请求（资源名 → 等待其完成的 Completer）。
  final Map<String, Completer<void>> _pendingResourceRequests =
      <String, Completer<void>>{};

  /// 同资源在途去重：资源名 → 在途 Future。
  final Map<String, Future<void>> _resourceSyncFutures =
      <String, Future<void>>{};

  /// 每个资源的本地写代次（乐观写/删除入队时自增）。
  /// 用于「提交后晚于拉取起点的写，须再拉一次对应资源」。
  final Map<String, int> _resourceWriteEpoch = <String, int>{};

  void _noteLocalWrite(String resource) {
    _resourceWriteEpoch[resource] = (_resourceWriteEpoch[resource] ?? 0) + 1;
  }

  /// `/api/me` 确认身份后调用：记录已确认身份，并按需迁移/封存旧数据、切换账号分区。
  ///
  /// 返回值：更新后的会话代次；若期间发生了更新的会话切换（例如用户切换账号）返回
  /// null，调用方必须立即中止后续写入。
  Future<int?> _applyConfirmedIdentity({
    required SharedPreferences prefs,
    required String url,
    required String memberId,
    required String instance,
    required int gen,
  }) async {
    if (gen != _sessionGen) return null;
    final targetScope = AccountScope.scopeKeyFor(
      serverUrl: url,
      memberId: memberId,
      instanceId: instance,
    );
    if (targetScope == accountScopeKey) {
      final identity = await AccountScope.rememberConfirmed(
        prefs,
        serverUrl: url,
        memberId: memberId,
        instanceId: instance,
      );
      if (gen != _sessionGen) return null;
      confirmedIdentity = identity;
      serverInstance = instance;
      _accountMemberId = memberId;
      return gen;
    }

    // 注意：歧义判断必须在 rememberConfirmed 覆盖该入口记录之前完成。
    final conflict = AccountScope.hasConflictingConfirmedFor(
      prefs,
      url,
      targetScope,
    );
    final legacyKeys = AccountScope.discoverLegacyAccountKeys(prefs);
    final identity = await AccountScope.rememberConfirmed(
      prefs,
      serverUrl: url,
      memberId: memberId,
      instanceId: instance,
    );
    if (gen != _sessionGen) return null;

    var keepMemory = false;
    if (legacyKeys.isNotEmpty) {
      if (!conflict) {
        // 归属明确：旧版未分区缓存迁入当前分区（复制后移除旧 key）。
        final res = await AccountScope.adoptLegacyKeys(
          prefs,
          scopeKey: targetScope,
          baseKeys: legacyKeys,
          allowAdopt: true,
        );
        if (gen != _sessionGen) return null;
        // 目标分区已有数据时 adopt 内部改为封存 → 必须重新加载目标分区。
        keepMemory = res.sealedKeys == 0;
      } else {
        // 归属有歧义（该入口此前确认过其他实例/成员）：封存旧 key，保留原值与恢复入口。
        await AccountScope.adoptLegacyKeys(
          prefs,
          scopeKey: targetScope,
          baseKeys: legacyKeys,
          allowAdopt: false,
        );
        if (gen != _sessionGen) return null;
      }
    }

    if (keepMemory) {
      // 刚把旧缓存迁入当前分区：内存里就是这份数据（与迁入内容一致），保留本次已同步内容，
      // 只把写入目标切到新分区并把发件箱挂到该分区的 scoped key（内容已迁入）。
      accountScopeKey = targetScope;
      confirmedIdentity = identity;
      serverInstance = instance;
      _accountMemberId = memberId;
      if (_syncCursor.isEmpty) _loadSyncCursor(prefs);
      _loadBatchUnsupported(prefs);
      outbox.attach(prefs, storageKey: _prefsFor(prefs).key(kOutboxPrefsKey));
      _sessionGen++;
      _scheduler?.advanceEpoch(_sessionGen);
      notifyListeners();
      return _sessionGen;
    }
    // 其余情况：打开目标分区并重新加载该分区自己的缓存/游标/队列/本地库行。
    await _switchToScope(targetScope, identity: identity);
    return _sessionGen;
  }

  Future<void> _syncAllImpl({required bool force, OperationHandle? op}) async {
    if (!isConfigured) return;
    // 会话代次：切换账号/分区后，旧请求的晚到回包不再写入任何状态。
    var gen = _sessionGen;
    isSyncing = true;
    syncStartedAt = DateTime.now();
    lastError = null;
    syncErrors.clear();
    deferredResources = <String>{};
    _completedPageResources.clear();
    _forceRebuildResources.clear();
    lastSavedCacheResources = <String>{};
    _syncTaskStates.clear();
    _legacyTransportKind = null;
    _syncBatchRequestsThisRun = 0;
    _lastSyncOutboxFlushed = 0;
    notifyListeners();
    var regionRefreshPending = false;
    Map<String, dynamic>? briefRes;

    try {
      final syncUrl = serverUrl;
      final meRes = await client.me();
      op?.mark('http');
      if (gen != _sessionGen) return;
      final meMember = meRes['member'] as Map<String, dynamic>?;
      currentMember = meMember;
      final memberId = (meMember?['id'] ?? '').toString().trim();
      final instance = (meRes['instance'] ?? '').toString().trim();

      // 记录服务端能力与权限版本号（批量拉取协商用）。
      final capsRaw = meRes['capabilities'];
      final capsMap = capsRaw is Map
          ? capsRaw.map((k, v) => MapEntry(k.toString(), v))
          : null;
      serverCapabilities = capsMap;
      final permsRaw = meRes['perm_versions'];
      final meTripsPerm = permsRaw is Map && permsRaw['trips'] is num
          ? (permsRaw['trips'] as num).toInt()
          : null;
      serverTripsPermVersion = meTripsPerm;

      final cachePrefs = await SharedPreferences.getInstance();
      if (gen != _sessionGen) return;

      // v2.1 P0-A：`/api/me` 确认成员归属后即视为「可验证身份」：旧服务端缺少实例标识
      // 时按独立配置隔离（`|noinstance|<member>`），不靠同名成员猜测；记住已确认身份，
      // 必要时迁移/封存旧缓存并切换账号分区。
      if (memberId.isNotEmpty) {
        final nextGen = await _applyConfirmedIdentity(
          prefs: cachePrefs,
          url: syncUrl,
          memberId: memberId,
          instance: instance,
          gen: gen,
        );
        if (nextGen == null) return;
        gen = nextGen;
        // 切换分区时会重置内存账号态（含 currentMember / 能力缓存）：用本次 /api/me 恢复。
        currentMember = meMember;
        serverCapabilities = capsMap;
        serverTripsPermVersion = meTripsPerm;
        // 身份已由 `/api/me` 确认并绑定到对应分区：此时才补发该分区自己的待发队列
        // （旧账号/未确认身份的队列不会发到新地址或新账号）。
        if (outbox.pendingCount > 0) {
          try {
            final flushRes = await flushOutbox(includeFailed: false);
            _lastSyncOutboxFlushed += flushRes.delivered;
          } catch (e) {
            debugPrint('确认身份后补发离线写队列失败：$e');
          }
          if (gen != _sessionGen) return;
        }
      }

      final scoped = _prefsFor(cachePrefs);
      if (memberId.isNotEmpty) {
        await scoped.setString('cache_member_id', memberId);
      }
      if (instance.isNotEmpty) {
        await scoped.setString('me_instance', instance);
      }
      if (gen != _sessionGen) return;
      latestMonthlyInsight = memberId.isEmpty
          ? null
          : _decodeJsonMap(scoped.getString('insight_$memberId'));

      // 批量接口能力协商：按实例缓存「不支持」标记；/api/me 声明支持则清除
      // （同一实例上批量接口实际 404 的标记保留到实例变化，避免每次同步都重试）。
      _loadBatchUnsupported(cachePrefs);
      final capVal = serverCapabilities?['sync_pull'];
      final capSupported = capVal is num && capVal >= 1;
      if (capSupported) {
        final pullFailedSameInstance =
            instance.isNotEmpty && _batchPullFailedInstance == instance;
        if (pullFailedSameInstance) {
          _batchUnsupportedInstance = instance;
        } else {
          _batchUnsupportedInstance = null;
          _batchPullFailedInstance = null;
          try {
            final scopedPrefs = _prefsFor(cachePrefs);
            if (scopedPrefs.containsKey(_kBatchUnsupportedPrefsKey)) {
              await scopedPrefs.remove(_kBatchUnsupportedPrefsKey);
            }
            if (scopedPrefs.containsKey(_kBatchPullFailedPrefsKey)) {
              await scopedPrefs.remove(_kBatchPullFailedPrefsKey);
            }
          } catch (_) {}
        }
      } else if (instance.isNotEmpty) {
        await _persistBatchUnsupported(instance);
      }
      if (gen != _sessionGen) return;

      var resourcesDone = false;
      if (batchPullEnabled) {
        final outcome = await _syncAllBatch(force: force, gen: gen);
        if (gen != _sessionGen) return;
        if (outcome.status == 'abort') {
          // 错误已记入 lastError；不再扇出 legacy 单资源请求，保留旧数据。
          return;
        }
        if (outcome.status == 'done') {
          resourcesDone = true;
          briefRes = outcome.briefRes;
        }
        // 'fallback'：服务端不支持批量接口，继续走 legacy 路径（重新取简报/资源/成员）。
      }

      if (!resourcesDone) {
        // 简报单独 try：失败只记 lastError，不影响各资源同步与缓存保存。
        try {
          briefRes = await client.getTodayBriefing();
          if (gen != _sessionGen) return;
          briefing = briefRes['briefing'] as Map<String, dynamic>?;
        } catch (e) {
          if (gen == _sessionGen) lastError = '同步未完成：$e';
          debugPrint('同步今日简报失败：$e');
        }
        if (gen != _sessionGen) return;

        if (SyncToggles.instance.syncScheduler) {
          // P1-A §7.1：统一调度器（去重、优先级、无批次栅栏、保留用户名额）。
          await _syncAllLegacyScheduled(force: force);
        } else {
          // 开关关闭：保留原分批循环（kill switch 回退）。
          lastSyncTransport = 'legacy';
          _legacyTransportKind = 'legacy_batches';
          for (final batch in _syncBatches) {
            if (gen != _sessionGen) return;
            await Future.wait([
              for (final r in batch) _syncOneResource(r, force: force),
            ]);
          }
        }
        if (gen != _sessionGen) return;
        // 成员列表仍走专用接口（富字段），失败同样隔离。
        await _syncFamilyMembers();
        if (gen != _sessionGen) return;
      }

      if (isAdmin && showAdminFamilyLedger) {
        _diagMarkAttempt(
          'admin-family-transactions',
          transport: SyncDiagTransport.legacy,
          gen: gen,
        );
        try {
          final adminTx = await client.getAdminFamilyTransactions();
          if (gen != _sessionGen) return;
          adminFamilyTx = adminTx;
          _diagMarkSuccess(
            'admin-family-transactions',
            transport: SyncDiagTransport.legacy,
            gen: gen,
          );
        } catch (e) {
          if (gen == _sessionGen) {
            syncErrors['admin-family-transactions'] = e.toString();
            _diagMarkFailed(
              'admin-family-transactions',
              e,
              transport: SyncDiagTransport.legacy,
              gen: gen,
            );
          }
        }
      } else {
        adminFamilyTx = null;
      }
      if (gen != _sessionGen) return;

      // 家庭代取卡：并入常规同步（一次拉取安全共享视图），供首页聚焦、家庭责任区
      // 与本机提醒复用；失败不影响其它资源，下次同步重试。
      try {
        final pickupJson = await client.requestJson(
          'GET',
          '/api/pickup-cards?role=all&limit=100',
        );
        if (gen != _sessionGen) return;
        final rows = pickupJson['cards'];
        if (rows is List) {
          final normalized = jsonDecode(jsonEncode(rows)) as List;
          pickupCards = normalized.cast<Map<String, dynamic>>();
        }
      } catch (e) {
        if (gen == _sessionGen) debugPrint('同步家庭代取卡失败：$e');
      }
      if (gen != _sessionGen) return;

      lastSyncTime = DateTime.now()
          .toIso8601String()
          .substring(0, 19)
          .replaceFirst('T', ' ');
      lastSyncedAt = DateTime.now();
      if (briefRes != null && briefing != null) {
        await _saveCache(resources: const <String>{'briefing'});
      }
      await _saveSyncMetadata();
      if (gen != _sessionGen) return;
      if (reminderTypes(memberSettings).isNotEmpty ||
          memberSettings?['notify_prefs_json'] != null)
        await scheduleReminders();
      // 服务端简报的 region_used 与本机当前地区不一致（例如服务端 weather_city 还是旧值）：
      // 记下一次性 key，等 isSyncing 复位后在 finally 里异步重新生成，绝不在这里 await。
      if (briefRes != null) {
        regionRefreshPending = _claimRegionAutoRefresh(briefRes);
      }
    } catch (e) {
      if (gen == _sessionGen) lastError ??= '同步未完成：$e';
    } finally {
      _scheduledRoundActive = false;
      if (gen == _sessionGen && syncErrors.isNotEmpty) {
        lastError ??= '部分资源同步失败：${syncErrors.keys.join('、')}';
      }
      isSyncing = false;
      syncStartedAt = null;
      notifyListeners();
      if (regionRefreshPending && gen == _sessionGen) {
        unawaited(
          generateBriefingForCurrentRegion().catchError((Object e) {
            debugPrint('按当前地区自动重新生成简报失败：$e');
          }),
        );
      }
      // 若本轮不是经由 syncAll 链运行（例如权限刷新直接调用），轮末补消费排队的单资源请求。
      _pumpResourceQueue();
    }
  }

  // ===== v2.1 P1-A §7.1/7.2：批量拉取 _syncAllBatch =====

  static List<Map<String, dynamic>> _extractBatchRows(Object? raw) {
    if (raw is! List) return <Map<String, dynamic>>[];
    return raw
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  Future<_BatchSyncOutcome> _syncAllBatch({
    required bool force,
    required int gen,
  }) async {
    final clientTag = 'android/$kAppVersion';
    final allResources = _allSyncResources;
    final priorityList = <String>[];
    void addPriority(String raw) {
      final normalized = _normalizePriorityResource(raw);
      if (allResources.contains(normalized) &&
          !priorityList.contains(normalized)) {
        priorityList.add(normalized);
      }
    }

    for (final r in currentPageResources) {
      addPriority(r);
    }
    for (final r in _pendingResourceRequests.keys) {
      addPriority(r);
    }

    lastSyncTransport = 'batch';
    deferredResources = <String>{};
    _forceRebuildResources.clear();
    localDeltaStatus = <String, String>{};
    if (force) {
      for (final r in allResources) {
        _syncCursor.remove(r);
      }
    }

    var pending = <String>[...allResources];
    final rebuildAttempts = <String, int>{};
    final rebuildThisRound = <String>{};
    var membersObtained = false;
    var needMembersFallback = false;
    var briefingObtained = false;
    Map<String, dynamic>? briefRes;
    var instanceChangedHandled = false;
    const maxRounds = 6;
    const maxPagesPerResource = 60;

    for (var round = 0; round < maxRounds && pending.isNotEmpty; round++) {
      if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
      final requested = List<String>.of(pending);
      final requestedSet = requested.toSet();
      final cursorBeforeRound = <String, int>{
        for (final r in requested) r: _syncCursor[r] ?? 0,
      };
      final body = <String, dynamic>{
        'protocol': 1,
        'client': clientTag,
        'instance': serverInstance,
        if (serverTripsPermVersion != null)
          'perm_versions': <String, int>{'trips': serverTripsPermVersion!},
        if (priorityList.isNotEmpty) 'priority': priorityList,
        if (!membersObtained) 'want_members': true,
        if (!briefingObtained) 'want_briefing': true,
        'resources': <Map<String, dynamic>>[
          for (final r in requested)
            <String, dynamic>{'resource': r, 'after_seq': _syncCursor[r] ?? 0},
        ],
      };

      Map<String, dynamic> resp;
      try {
        _syncBatchRequestsThisRun++;
        resp = await client.syncPull(body);
      } on ApiException catch (e) {
        if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        final code = e.code ?? '';
        if (e.statusCode == 404 ||
            e.statusCode == 405 ||
            (e.statusCode == 400 &&
                (code.isEmpty ||
                    code == 'invalid_body' ||
                    code == 'not_supported' ||
                    code == 'unsupported'))) {
          // 服务端不支持批量接口：按实例缓存禁用标记，回退 legacy（数据保留）。
          final inst = serverInstance ?? '';
          await _persistBatchUnsupported(inst, pullFailed: true);
          lastSyncTransport = 'legacy';
          _legacyTransportKind = null;
          return const _BatchSyncOutcome('fallback');
        }
        // 401/403/429/5xx 等：记错并中止批量路径（不扇出 legacy）。
        lastError = '同步未完成：$e';
        for (final r in requested) {
          _diagMarkFailed(r, e, transport: SyncDiagTransport.batch, gen: gen);
        }
        return const _BatchSyncOutcome('abort');
      } catch (e) {
        if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        lastError = '同步未完成：$e';
        for (final r in requested) {
          _diagMarkFailed(r, e, transport: SyncDiagTransport.batch, gen: gen);
        }
        return const _BatchSyncOutcome('abort');
      }
      if (gen != _sessionGen) return const _BatchSyncOutcome('abort');

      // 实例变化（顶层 instance_changed 或响应 instance 与当前不一致）：全部游标失效，
      // 清游标 + 重置本地库水位后从 after_seq=0 全量重建（只重试一次）。
      final respInstance = (resp['instance'] ?? '').toString().trim();
      final instMismatch =
          resp['instance_changed'] == true ||
          (respInstance.isNotEmpty &&
              serverInstance != null &&
              serverInstance!.isNotEmpty &&
              respInstance != serverInstance);
      if (instMismatch) {
        if (instanceChangedHandled) {
          lastError = '同步未完成：服务端实例已变化';
          for (final r in requested) {
            _diagMarkFailedCode(
              r,
              'instance_changed',
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
          }
          return const _BatchSyncOutcome('abort');
        }
        instanceChangedHandled = true;
        for (final r in allResources) {
          _syncCursor.remove(r);
          _forceRebuildResources.add(r);
        }
        await _persistSyncCursorSerialized();
        for (final r in allResources) {
          await _resetLocalDeltaState(r);
        }
        if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        pending = <String>[...allResources];
        continue;
      }

      final respPerms = resp['perm_versions'];
      int? respTripsPerm;
      if (respPerms is Map && respPerms['trips'] is num) {
        respTripsPerm = (respPerms['trips'] as num).toInt();
        serverTripsPermVersion = respTripsPerm;
      }

      // 成员列表（附属读）。
      final membersPayload = resp['members'];
      if (membersPayload is Map) {
        final st = membersPayload['status']?.toString();
        if (st == 'ok') {
          familyMembers = _extractBatchRows(membersPayload['items']);
          _bumpDataChangeTick();
          syncErrors.remove('family-members');
          _diagMarkSuccess(
            'family-members',
            transport: SyncDiagTransport.batch,
            gen: gen,
          );
          membersObtained = true;
          needMembersFallback = false;
          try {
            await _saveCache(resources: const <String>{'family-members'});
          } catch (_) {}
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        } else if (!membersObtained) {
          needMembersFallback = true;
        }
      } else if (!membersObtained) {
        needMembersFallback = true;
      }

      // 今日简报（附属读）。
      bool handleBriefingPayload(Map<String, dynamic> payload) {
        final st = payload['status']?.toString();
        if (st == 'ok') {
          final b = payload['briefing'];
          briefing = b is Map ? Map<String, dynamic>.from(b) : null;
          if (briefing != null) {
            briefRes = briefing;
            briefingObtained = true;
            _bumpDataChangeTick();
          } else {
            briefingObtained = true;
          }
          return true;
        }
        if (st == 'not_found') {
          briefing = null;
          briefingObtained = true;
          return true;
        }
        return false;
      }

      var briefingHandledThisRound = false;
      final briefingPayload = resp['briefing'];
      if (briefingObtained) {
        briefingHandledThisRound = true;
      } else if (briefingPayload is Map) {
        briefingHandledThisRound = handleBriefingPayload(
          Map<String, dynamic>.from(briefingPayload),
        );
      }
      if (!briefingHandledThisRound && !briefingObtained) {
        // deferred / not_requested / 字段缺失：回退单资源简报接口一次。
        briefingObtained = true;
        try {
          final br = await client.getTodayBriefing();
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
          briefRes = br;
          briefing = br['briefing'] as Map<String, dynamic>?;
        } catch (e) {
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
          lastError = '同步未完成：$e';
          debugPrint('同步今日简报失败：$e');
        }
      }

      final rawResults = resp['results'];
      if (rawResults is! List) {
        lastError = '同步未完成：批量响应格式异常';
        return const _BatchSyncOutcome('abort');
      }
      final results = rawResults
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final nextPending = <String>[];
      final processed = <String>{};
      final deferredThisRound = <String>{};
      rebuildThisRound.clear();

      for (final result in results) {
        if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        final resource = (result['resource'] ?? '').toString();
        if (!requestedSet.contains(resource) ||
            !allResources.contains(resource)) {
          continue;
        }
        processed.add(resource);
        final status = (result['status'] ?? '').toString();
        final permChangedFlag = result['perm_changed'] == true;

        if (status == 'ok') {
          _diagMarkAttempt(
            resource,
            transport: SyncDiagTransport.batch,
            gen: gen,
          );
          final buffers = <Map<String, dynamic>>[
            ..._extractBatchRows(result['rows']),
          ];
          var lastResult = result;
          var pageHasMore = result['has_more'] == true;
          var nextCursor = (result['next_cursor'] ?? '').toString();
          var protocolFailure = false;
          var abortRound = false;
          var followStatus = 'ok';
          var pageCount = 1;
          if (pageHasMore && nextCursor.isEmpty) {
            syncErrors[resource] = '批量响应缺少续页游标';
            protocolFailure = true;
          }
          while (pageHasMore &&
              nextCursor.isNotEmpty &&
              !protocolFailure &&
              !abortRound) {
            if (++pageCount > maxPagesPerResource) {
              syncErrors[resource] = '分页超过 $maxPagesPerResource 页';
              protocolFailure = true;
              break;
            }
            final prevCursor = nextCursor;
            final followBody = <String, dynamic>{
              'protocol': 1,
              'client': clientTag,
              'instance': serverInstance,
              if (serverTripsPermVersion != null)
                'perm_versions': <String, int>{
                  'trips': serverTripsPermVersion!,
                },
              'priority': <String>[resource],
              'want_members': false,
              'want_briefing': false,
              'resources': <Map<String, dynamic>>[
                <String, dynamic>{'resource': resource, 'cursor': nextCursor},
              ],
            };
            Map<String, dynamic> followResp;
            try {
              followResp = await client.syncPull(followBody);
            } on ApiException catch (e) {
              if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
              if (e.statusCode == 401 ||
                  e.statusCode == 403 ||
                  e.statusCode == 429 ||
                  e.statusCode >= 500) {
                lastError = '同步未完成：$e';
                abortRound = true;
                break;
              }
              syncErrors[resource] = e.toString();
              protocolFailure = true;
              break;
            } catch (e) {
              if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
              lastError = '同步未完成：$e';
              abortRound = true;
              break;
            }
            if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
            final followPerms = followResp['perm_versions'];
            if (followPerms is Map && followPerms['trips'] is num) {
              serverTripsPermVersion = (followPerms['trips'] as num).toInt();
            }
            Map<String, dynamic>? followResult;
            final followList = followResp['results'];
            if (followList is List) {
              for (final item in followList) {
                if (item is Map && item['resource']?.toString() == resource) {
                  followResult = Map<String, dynamic>.from(item);
                  break;
                }
              }
            }
            if (followResult == null) {
              syncErrors[resource] = '批量响应缺少 $resource 结果';
              protocolFailure = true;
              break;
            }
            final fStatus = (followResult['status'] ?? '').toString();
            if (fStatus == 'ok') {
              lastResult = followResult;
              buffers.addAll(_extractBatchRows(followResult['rows']));
              pageHasMore = followResult['has_more'] == true;
              final next = (followResult['next_cursor'] ?? '').toString();
              if (pageHasMore && (next.isEmpty || next == prevCursor)) {
                syncErrors[resource] = '分页游标未推进';
                protocolFailure = true;
                break;
              }
              nextCursor = next;
              continue;
            }
            if (fStatus == 'unchanged') {
              pageHasMore = false;
              break;
            }
            // rebuild_required / deferred / too_large / forbidden / error → 中止该资源。
            followStatus = fStatus;
            break;
          }
          if (abortRound) {
            _diagMarkFailedCode(
              resource,
              'batch_aborted',
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
            return const _BatchSyncOutcome('abort');
          }
          if (protocolFailure) {
            _diagMarkFailedCode(
              resource,
              sanitizeSyncErrorText(syncErrors[resource] ?? ''),
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
            _syncTaskStates[resource] = SyncTaskState.failed;
            _markResourceSettled(resource);
            continue;
          }
          if (followStatus == 'rebuild_required') {
            // 续页中要求重建：丢弃缓冲，按 rebuild_required 走下一轮全量重建。
            final attempts = rebuildAttempts[resource] ?? 0;
            rebuildThisRound.add(resource);
            _forceRebuildResources.add(resource);
            _syncCursor.remove(resource);
            await _persistSyncCursorSerialized();
            await _resetLocalDeltaState(resource);
            if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
            if (attempts < 1) {
              rebuildAttempts[resource] = attempts + 1;
              nextPending.add(resource);
              _diagMarkDeferred(
                resource,
                transport: SyncDiagTransport.batch,
                gen: gen,
              );
            } else {
              syncErrors[resource] = '需要重建但未完成';
              _diagMarkFailedCode(
                resource,
                'rebuild_failed',
                transport: SyncDiagTransport.batch,
                gen: gen,
              );
              _syncTaskStates[resource] = SyncTaskState.failed;
              _markResourceSettled(resource);
            }
            continue;
          }
          if (followStatus == 'deferred') {
            nextPending.add(resource);
            deferredThisRound.add(resource);
            _diagMarkDeferred(
              resource,
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
            continue;
          }
          if (followStatus == 'error' ||
              followStatus == 'too_large' ||
              followStatus == 'forbidden') {
            await _legacyFallbackResource(resource, gen: gen);
            if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
            _markResourceSettled(resource);
            continue;
          }
          final oldCursor = cursorBeforeRound[resource] ?? 0;
          final rawNextSeq = lastResult['next_seq'];
          final newWatermark = rawNextSeq is num
              ? rawNextSeq.toInt()
              : oldCursor;
          final rawUpper = lastResult['upper_bound'];
          final upperBound = rawUpper is num ? rawUpper.toInt() : null;
          final replace =
              force ||
              oldCursor == 0 ||
              permChangedFlag ||
              result['perm_changed'] == true ||
              _forceRebuildResources.contains(resource);
          await _commitResourceRows(
            resource,
            buffers,
            replace: replace,
            afterSeq: newWatermark,
            upperBound: upperBound,
            permVersion: respTripsPerm,
            transport: 'batch',
            gen: gen,
          );
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
          _forceRebuildResources.remove(resource);
          _markResourceSettled(resource);
          continue;
        }

        if (status == 'unchanged') {
          final rawNextSeq = result['next_seq'];
          final nextSeq = rawNextSeq is num ? rawNextSeq.toInt() : null;
          final oldCursor = cursorBeforeRound[resource] ?? 0;
          if (nextSeq != null && nextSeq > (_syncCursor[resource] ?? 0)) {
            _syncCursor[resource] = nextSeq;
            await _persistSyncCursorSerialized();
          }
          if (oldCursor > 0 && nextSeq == null) {
            // 无新水位：保留旧游标不变。
          }
          syncErrors.remove(resource);
          _syncTaskStates[resource] = SyncTaskState.done;
          _diagMarkSuccess(
            resource,
            transport: SyncDiagTransport.batch,
            gen: gen,
          );
          _markResourceSettled(resource);
          continue;
        }

        if (status == 'rebuild_required') {
          final attempts = rebuildAttempts[resource] ?? 0;
          rebuildThisRound.add(resource);
          _forceRebuildResources.add(resource);
          _syncCursor.remove(resource);
          await _persistSyncCursorSerialized();
          await _resetLocalDeltaState(resource);
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
          if (attempts < 1) {
            rebuildAttempts[resource] = attempts + 1;
            nextPending.add(resource);
            _diagMarkDeferred(
              resource,
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
          } else {
            syncErrors[resource] = '需要重建但未完成';
            _diagMarkFailedCode(
              resource,
              'rebuild_failed',
              transport: SyncDiagTransport.batch,
              gen: gen,
            );
            _syncTaskStates[resource] = SyncTaskState.failed;
            _markResourceSettled(resource);
          }
          continue;
        }

        if (status == 'deferred') {
          nextPending.add(resource);
          deferredThisRound.add(resource);
          _diagMarkDeferred(
            resource,
            transport: SyncDiagTransport.batch,
            gen: gen,
          );
          continue;
        }

        // too_large / forbidden / error：仅该资源回退 legacy 单资源接口。
        String? errCode;
        final errRaw = result['error'];
        if (errRaw is Map && errRaw['code'] != null) {
          errCode = errRaw['code'].toString();
        }
        if (status == 'error' && errCode == 'invalid_cursor') {
          _syncCursor.remove(resource);
          await _persistSyncCursorSerialized();
          await _resetLocalDeltaState(resource);
          if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
          await _syncOneResource(
            resource,
            force: true,
            transport: SyncDiagTransport.fallback,
          );
        } else {
          await _syncOneResource(
            resource,
            force: false,
            transport: SyncDiagTransport.fallback,
          );
        }
        if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
        _markResourceSettled(resource);
      }

      for (final r in requested) {
        if (!processed.contains(r) && !nextPending.contains(r)) {
          syncErrors[r] = '批量响应缺少 $r 结果';
          _diagMarkFailedCode(
            r,
            'missing_result',
            transport: SyncDiagTransport.batch,
            gen: gen,
          );
          _syncTaskStates[r] = SyncTaskState.failed;
          _markResourceSettled(r);
        }
      }

      pending = nextPending;
      deferredResources = deferredThisRound;
      if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
    }

    deferredResources = pending.toSet();
    for (final r in pending) {
      _diagMarkDeferred(r, transport: SyncDiagTransport.batch, gen: gen);
    }
    if (needMembersFallback && !membersObtained) {
      await _syncFamilyMembers(transport: SyncDiagTransport.fallback);
      if (gen != _sessionGen) return const _BatchSyncOutcome('abort');
    }
    return _BatchSyncOutcome('done', briefRes: briefRes);
  }

  /// 批量结果中单资源不可用时的 legacy 单资源回退（too_large / forbidden / error）。
  Future<void> _legacyFallbackResource(
    String resource, {
    required int gen,
  }) async {
    await _syncOneResource(
      resource,
      force: false,
      transport: SyncDiagTransport.fallback,
    );
  }

  /// 提交一个资源的批量拉取结果：内存合并 → 本地库事务增量 → 资源缓存 → 游标推进。
  Future<void> _commitResourceRows(
    String resource,
    List<Map<String, dynamic>> rows, {
    required bool replace,
    int? afterSeq,
    int? upperBound,
    int? permVersion,
    required String transport,
    required int gen,
  }) async {
    if (resource == 'messages' && SyncToggles.instance.chatIncremental) {
      // P0-D §6.1：批量路径的 messages 也走同一套聊天合并（待发气泡保护 / 墓碑 / 队列核对）。
      await _applyChatSyncMerge(rows, replace: replace);
      if (gen != _sessionGen) return;
      _bumpDataChangeTick();
    } else {
      final merged = _mergeServerRows(resource, rows, replace: replace);
      await _assignResourceRows(resource, merged);
      if (gen != _sessionGen) return;
    }
    // 本地库事务增量（尽力而为，失败回退 prefs 不影响同步）。
    await _commitLocalDelta(
      resource,
      rows,
      replace: replace,
      afterSeq: afterSeq,
      upperBound: upperBound,
      permVersion: permVersion,
    );
    if (gen != _sessionGen) return;
    // 先写资源缓存再推进游标：缓存写失败保留旧水位。
    try {
      await _saveCache(resources: <String>{resource});
    } catch (e) {
      if (gen != _sessionGen) return;
      syncErrors[resource] = '缓存写入失败：$e';
      _syncTaskStates[resource] = SyncTaskState.failed;
      _diagMarkFailedCode(
        resource,
        'cache_write',
        transport: transport,
        gen: gen,
      );
      debugPrint('保存 $resource 缓存失败：$e');
      return;
    }
    if (gen != _sessionGen) return;
    if (afterSeq != null) {
      final old = _syncCursor[resource] ?? 0;
      if (afterSeq > old) _syncCursor[resource] = afterSeq;
    }
    await _persistSyncCursorSerialized();
    if (gen != _sessionGen) return;
    syncErrors.remove(resource);
    _syncTaskStates[resource] = SyncTaskState.done;
    _diagMarkSuccess(resource, transport: transport, gen: gen);
    lastSyncedAt = DateTime.now();
    notifyListeners();
  }

  // ===== v2.1 P1-B §8 B：本地库事务增量 =====

  static String? _localDeltaTableFor(String resource) {
    switch (resource) {
      case 'transactions':
        return 'transactions';
      case 'messages':
      case 'family_messages':
        return 'family_messages';
      case 'trips':
        return 'trips';
      default:
        return null;
    }
  }

  Future<LocalDatabase> _openLocalDbForDelta() {
    final opener = localDbOpener;
    final future = opener != null ? opener() : LocalDatabase.open();
    return future.timeout(const Duration(seconds: 2));
  }

  Future<void> _commitLocalDelta(
    String resource,
    List<Map<String, dynamic>> rawRows, {
    required bool replace,
    int? afterSeq,
    int? upperBound,
    int? permVersion,
  }) async {
    final table = _localDeltaTableFor(resource);
    if (table == null) return;
    if (!SyncToggles.instance.localDeltaTables || accountScopeKey.isEmpty) {
      localDeltaStatus[resource] = 'skipped';
      lastLocalDeltaResult = 'skipped';
      return;
    }
    try {
      final db = await _openLocalDbForDelta();
      final result = await db.applyResourceDelta(
        scope: accountScopeKey,
        resource: table,
        rows: rawRows,
        replace: replace,
        afterSeq: afterSeq,
        nextCursor: null,
        upperBound: upperBound,
        permVersion: permVersion,
      );
      final status = 'applied:commit${result.commitVersion}';
      localDeltaStatus[resource] = status;
      lastLocalDeltaResult = status;
    } catch (e) {
      localDeltaStatus[resource] = 'error';
      lastLocalDeltaResult = 'error: $e';
      debugPrint('本地库增量写入失败（回退 prefs）：$e');
    }
  }

  /// 重建前清空 `(scope, resource)` 的本地库水位（保留旧业务行；失败忽略）。
  Future<void> _resetLocalDeltaState(String resource) async {
    final table = _localDeltaTableFor(resource);
    if (table == null) return;
    if (!SyncToggles.instance.localDeltaTables || accountScopeKey.isEmpty) {
      return;
    }
    try {
      final db = await _openLocalDbForDelta();
      await db.resetResourceState(accountScopeKey, table);
    } catch (e) {
      debugPrint('重置本地库同步水位失败（忽略）：$e');
    }
  }

  // ===== v2.1 P1-A §7.1：legacy 路径统一调度器 =====

  SyncScheduler? _scheduler;
  bool _scheduledRoundActive = false;

  SyncScheduler _ensureScheduler() {
    final existing = _scheduler;
    if (existing != null) {
      if (existing.epoch != _sessionGen) {
        existing.advanceEpoch(_sessionGen);
      }
      return existing;
    }
    final created = SyncScheduler(
      maxConcurrent: 4,
      reservedForUser: 1,
      userPriorityThreshold: 100,
      epoch: _sessionGen,
      runTask: (resource, {required forceFull}) async {
        await _runSyncResourceDirect(resource, forceFull: forceFull);
        return !syncErrors.containsKey(resource);
      },
      onStateChanged: (resource, state, error) {
        _syncTaskStates[resource] = state;
      },
      onFailed: (resource, error) {
        if (!syncErrors.containsKey(resource)) {
          syncErrors[resource] = error.trim().isEmpty ? '同步失败' : error;
        }
        _syncTaskStates[resource] = SyncTaskState.failed;
      },
    );
    _scheduler = created;
    return created;
  }

  Future<void> _syncAllLegacyScheduled({required bool force}) async {
    lastSyncTransport = 'legacy';
    _legacyTransportKind = 'legacy_scheduled';
    final scheduler = _ensureScheduler();
    final page = currentPageResources.map(_normalizePriorityResource).toSet();
    _scheduledRoundActive = true;
    try {
      final futures = <Future<SyncTaskOutcome>>[];
      for (final r in _allSyncResources) {
        futures.add(
          scheduler.request(
            r,
            priority: page.contains(r) ? 10 : 0,
            forceFull: force,
          ),
        );
      }
      await Future.wait(futures);
    } finally {
      _scheduledRoundActive = false;
    }
  }

  /// 单资源同步（写后校正 / 手动刷新 / 重试失败项用）。
  ///
  /// v2.1 P0-B §4.2：
  /// - 同一资源的在途请求去重（返回同一个 Future）；
  /// - 有全量/其他同步在跑时不再静默丢弃：排队到当前轮结束后执行，等待方在真正刷新
  ///   完成后才 resolve（或拿到错误）；
  /// - 空闲时直接执行（顺序串行）。
  Future<void> syncResource(String resource) {
    final existing = _resourceSyncFutures[resource];
    if (existing != null) return existing;

    final completer = Completer<void>();
    late final Future<void> fut;
    fut = completer.future.whenComplete(() {
      if (identical(_resourceSyncFutures[resource], fut)) {
        _resourceSyncFutures.remove(resource);
      }
    });
    _resourceSyncFutures[resource] = fut;

    if (!isConfigured) {
      completer.complete();
      return fut;
    }

    // P1-A §7.1：调度器开启时走统一调度器（用户动作优先级 100 可使用保留名额）。
    // 全量同步尚未进入资源阶段（例如仍在 /api/me）或运行在批量路径时，排队等本轮结束。
    final schedulerMode = SyncToggles.instance.syncScheduler;
    final canUseSchedulerNow =
        schedulerMode &&
        (_scheduledRoundActive || (_syncAllFuture == null && !isSyncing));
    if (canUseSchedulerNow) {
      final scheduler = _ensureScheduler();
      _syncTaskStates[resource] = SyncTaskState.queued;
      final outcomeFuture = scheduler.request(resource, priority: 100);
      if (_scheduledRoundActive) {
        // 已排队任务升级为用户优先后触发一次重新出队（同级 epoch 不会使任何任务失效）。
        scheduler.advanceEpoch(scheduler.epoch);
      }
      unawaited(
        outcomeFuture
            .then((outcome) {
              if (!outcome.ok &&
                  !outcome.stale &&
                  outcome.error != null &&
                  !syncErrors.containsKey(resource)) {
                syncErrors[resource] = outcome.error!;
              }
              if (!completer.isCompleted) completer.complete();
            })
            .catchError((Object e) {
              if (!completer.isCompleted) completer.complete();
            }),
      );
      return fut;
    }

    _pendingResourceRequests[resource] = completer;
    _pumpResourceQueue();
    return fut;
  }

  /// 消费排队的单资源请求：若已有全量同步在跑，等其轮次结束后由 [_drainQueuedResourceRequests]
  /// 继续消费；若已有单资源链在跑，由那条链的 while 循环继续消费；否则立即开始新链。
  void _pumpResourceQueue() {
    if (_syncAllFuture != null || _directSyncFuture != null || isSyncing)
      return;
    if (_pendingResourceRequests.isEmpty) return;
    late final Future<void> fut;
    fut = _drainQueuedResourceRequests().whenComplete(() {
      if (identical(_directSyncFuture, fut)) _directSyncFuture = null;
      // 收尾瞬间新到的请求：防御性再泵一次。
      if (_pendingResourceRequests.isNotEmpty &&
          _syncAllFuture == null &&
          _directSyncFuture == null) {
        _pumpResourceQueue();
      }
    });
    _directSyncFuture = fut;
  }

  /// 直接执行一次单资源同步（旧 `syncResource` 主体；内部吞掉错误并记入 [syncErrors]）。
  /// [forceFull] 为 true 时忽略本地游标整表重建（调度器 forceFull / 重试修复）。
  Future<void> _runSyncResourceDirect(
    String resource, {
    bool forceFull = false,
  }) async {
    if (!isConfigured) return;
    final gen = _sessionGen;
    final ownsSyncState = !_scheduledRoundActive;
    if (ownsSyncState) {
      isSyncing = true;
      syncStartedAt = DateTime.now();
      lastError = null;
      lastSavedCacheResources = <String>{};
      _syncTaskStates[resource] = SyncTaskState.running;
      notifyListeners();
    }
    try {
      if (resource == 'family-members') {
        await _syncFamilyMembers();
      } else if (resource == 'member-settings' ||
          _listForResource(resource) != null) {
        await _syncOneResource(resource, force: forceFull);
      } else {
        _diagMarkSkipped(resource, gen: gen);
      }
      if (gen != _sessionGen) return;
      lastSyncedAt = DateTime.now();
    } catch (e) {
      if (gen == _sessionGen) {
        syncErrors[resource] = e.toString();
        _syncTaskStates[resource] = SyncTaskState.failed;
        debugPrint('同步资源 $resource 失败：$e');
      }
    } finally {
      if (ownsSyncState) {
        if (gen == _sessionGen && syncErrors.isNotEmpty) {
          lastError = '部分资源同步失败：${syncErrors.keys.join('、')}';
        }
        isSyncing = false;
        syncStartedAt = null;
      }
      if (gen == _sessionGen) {
        _syncTaskStates[resource] = syncErrors.containsKey(resource)
            ? SyncTaskState.failed
            : SyncTaskState.done;
        _markResourceSettled(resource);
      }
      notifyListeners();
    }
  }

  Future<void> _syncResourceAfterWrite(String resource) async {
    if (!isConfigured) return;
    try {
      if (resource == 'member-settings' || _listForResource(resource) != null) {
        await syncResource(resource);
      } else if (resource == 'family-members') {
        lastSavedCacheResources = <String>{};
        await _syncFamilyMembers();
      }
    } catch (e) {
      debugPrint('写后刷新 $resource 失败：$e');
    }
  }

  // ===== 离线写队列（Outbox）：乐观更新 → 入队 → 发送 → 冲突/失败处理 =====

  Future<Map<String, dynamic>> _sendOutboxEntryWith(
    LifeOsApiClient api,
    OutboxEntry entry,
  ) {
    if (entry.isDelete) {
      return api.deleteResource(entry.resource, entry.id);
    }
    return api.upsertResource(entry.resource, entry.payload);
  }

  /// 409 冲突：用服务端当前行覆盖本地乐观值，随后由 flush 把该条从队列移除。
  Future<void> _resolveOutboxConflictWith(
    LifeOsApiClient api,
    OutboxEntry entry,
    ApiException error, {
    required int gen,
    required String scopeKey,
  }) async {
    // 409 响应若自带最新服务端行（如行程 rev_conflict 的 row），直接用它刷新本地，
    // 少一次列表拉取；未携带时再按 id 拉取。
    final carried = error.row;
    final serverRow = (carried != null && carried.isNotEmpty)
        ? carried
        : await _fetchServerRowWith(api, entry.resource, entry.id);
    if (gen != _sessionGen || scopeKey != accountScopeKey) {
      // 账号已切换：旧请求的冲突回滚不得写入新账号的内存/缓存。
      throw StateError('账号已切换，取消旧请求的冲突回滚');
    }
    _applyServerRow(entry.resource, entry.id, serverRow);
    await _saveCache();
  }

  Future<Map<String, dynamic>?> _fetchServerRowWith(
    LifeOsApiClient api,
    String resource,
    String id,
  ) async {
    if (resource == 'member-settings') {
      final rows = await api.listResource('member-settings');
      return rows.isEmpty ? null : rows.first;
    }
    final rows = await api.listResource(resource);
    for (final row in rows) {
      if (_rowKeyOf(resource, row) == id || row['id']?.toString() == id) {
        return row;
      }
    }
    return null;
  }

  /// 发送 outbox 队列。
  ///
  /// - [includeFailed] 为 true（默认，手动重试）：先把 failed 记录恢复为 pending 再全部发送；
  /// - 自动补发（init / syncAll / 写后 / 网络恢复）请传 false：4xx 的 failed 记录只有用户
  ///   手动重试才会重发，避免毒丸 payload 反复失败。
  ///
  /// 成功/幂等删除/409 已解决的条目的资源会在后台再做一次单资源增量同步。
  /// v2.1：发送函数绑定 flush 开始时的地址/密钥；期间切换账号则旧条目只会发往旧地址，
  /// 结束后也不再为新账号触发写后刷新。
  Future<OutboxFlushResult> flushOutbox({bool includeFailed = true}) async {
    final queue = outbox;
    if (!isConfigured) {
      return OutboxFlushResult(
        pendingRemaining: queue.pendingCount,
        failedRemaining: queue.failedCount,
      );
    }
    final gen = _sessionGen;
    final scopeKey = accountScopeKey;
    // §13.2：补发写队列作为一个独立逻辑操作（嵌套在 syncAll 内时恢复外层操作号）。
    final op = OperationTraceStore.instance.begin('outbox_flush');
    op.mark('queue');
    var opClosed = false;
    void closeOp({bool failed = false, String? errorCode}) {
      if (opClosed) return;
      opClosed = true;
      op.mark('notify');
      op.finish(status: failed ? 'failed' : 'ok', errorCode: errorCode);
    }

    try {
      // 用 client getter 在 flush 开始时绑定当前配置（真实环境按当前地址/密钥新建，
      // 测试子类可覆盖 client 注入假客户端）；中途切换账号由 gen/scopeKey 拦截。
      final api = client;
      if (includeFailed) await queue.retryFailed();
      final before = Set<OutboxEntry>.identity()..addAll(queue.entries);
      final result = await queue.flush(
        send: (entry) => _sendOutboxEntryWith(api, entry),
        onConflict: (entry, error) => _resolveOutboxConflictWith(
          api,
          entry,
          error,
          gen: gen,
          scopeKey: scopeKey,
        ),
      );
      op.mark('http');
      if (gen != _sessionGen || scopeKey != accountScopeKey) {
        closeOp();
        return result;
      }
      final removed = before
          .where((e) => !queue.entries.contains(e))
          .toList(growable: false);
      final resources = <String>{for (final e in removed) e.resource};
      for (final r in resources) {
        unawaited(_syncResourceAfterWrite(r));
      }
      op.mark('merge');
      closeOp(
        failed: result.failed > 0,
        errorCode: result.failed > 0 ? 'outbox_failed' : null,
      );
      return result;
    } catch (e) {
      closeOp(failed: true, errorCode: sanitizeSyncError(e));
      rethrow;
    }
  }

  void _flushOutboxInBackground() {
    if (!_canAutoFlushOutbox) return;
    unawaited(
      flushOutbox(includeFailed: false).catchError((Object e) {
        debugPrint('后台补发写队列失败：$e');
        return const OutboxFlushResult();
      }),
    );
  }

  /// 后台自动补发的前置条件：账号身份已确认，且发件箱确实绑定在当前确认分区的
  /// scoped key 上。身份未确认（旧全局 outbox_v1 / 切号待确认）时暂停自动重放，
  /// 队列原样保留，待 `/api/me` 确认归属后由 syncAll 补发到对应账号。
  bool get _canAutoFlushOutbox {
    final id = confirmedIdentity;
    if (id == null) return false;
    if (accountScopeKey.isEmpty || accountScopeKey != id.scopeKey) return false;
    if (outbox.isBoundEmpty || outbox.pendingCount == 0) return false;
    final scopedKey = AccountScope.scopedKey(kOutboxPrefsKey, accountScopeId);
    return outbox.storageKey == scopedKey;
  }

  /// 乐观 upsert：先改本地列表 + 写缓存 + 通知界面，再把写操作放入 outbox 并后台发送。
  Future<void> _optimisticUpsert(
    String resource,
    Map<String, dynamic> row, {
    bool triggerFlush = true,
  }) async {
    _noteLocalWrite(resource);
    _bumpDataChangeTick();
    final id = _rowKeyOf(resource, row);
    final list = _listForResource(resource);
    if (list != null) {
      final rowId = row['id']?.toString() ?? id;
      final idx = list.indexWhere(
        (e) => _rowKeyOf(resource, e) == id || e['id']?.toString() == rowId,
      );
      if (idx >= 0) {
        list[idx] = {...list[idx], ...row};
      } else {
        list.insert(0, Map<String, dynamic>.from(row));
      }
    }
    notifyListeners();
    await _saveCache();
    await outbox.enqueueUpsert(resource, id, row);
    if (triggerFlush) _flushOutboxInBackground();
  }

  /// v1.7：公开的通用乐观 upsert（homework / shift-templates / shift-exceptions /
  /// trips / trip-participants / trip-memories 等走 generic 接口的资源）。
  /// 先更新本地列表与缓存，再进 outbox 后台发送；失败/重试由 outbox 机制处理。
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    await _optimisticUpsert(resource, row);
  }

  // ===== v1.7 同行邀请：确认 / 不接受 / 隐藏名字 / 退出同行（trip-participants）=====
  //
  // 方案 §5：companion_ids_json 只是「邀请名单」；被邀请的家人本人在 trip_participants
  // 行上确认（status='confirmed'）后才算同行，服务端自动生成的邀请行应为 'offered'。
  // 这里所有写操作都复用既有 outbox：乐观更新本地 → 入队 → 立即尝试 flush →
  // 按队列里该条的终态给结果；服务端明确拒绝（4xx）时回滚本地乐观值。

  /// 某个成员在 [tripId] 上的参与者行（含软删/待确认行；无则 null）。
  Map<String, dynamic>? tripParticipantRow(String tripId, String memberId) {
    if (tripId.isEmpty || memberId.isEmpty) return null;
    final key = '$tripId|$memberId';
    for (final r in tripParticipants) {
      if (_rowKeyOf('trip-participants', r) == key) return r;
    }
    return null;
  }

  bool _isDeletedLocalRow(Map<String, dynamic>? row) {
    final d = row?['deleted_at'];
    if (d == null) return false;
    final s = d.toString().trim();
    return s.isNotEmpty && s != '0' && s != 'null';
  }

  /// 当前成员在 [tripId] 上是否有一条活跃的待确认邀请（status='offered' 且未软删）。
  bool hasPendingTripInvite(String tripId) {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (me.isEmpty) return false;
    final row = tripParticipantRow(tripId, me);
    if (row == null || _isDeletedLocalRow(row)) return false;
    return normalizeTripParticipantStatus(row['status']) ==
        kTripParticipantOffered;
  }

  /// 当前成员在 [tripId] 上是否已确认同行（owner 自己的行缺失时按「是 owner 即可」在
  /// trip_scope 里处理，这里只判断参与者行本身）。
  bool isConfirmedTripParticipant(String tripId) {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (me.isEmpty) return false;
    final row = tripParticipantRow(tripId, me);
    if (row == null || _isDeletedLocalRow(row)) return false;
    return normalizeTripParticipantStatus(row['status']) ==
        kTripParticipantConfirmed;
  }

  bool _isTripOwnerOf(String tripId, String memberId) {
    for (final t in trips) {
      if ((t['id'] ?? '').toString() != tripId) continue;
      final owner = (t['owner_id'] ?? '').toString().trim();
      return owner.isNotEmpty && owner == memberId;
    }
    return false;
  }

  /// 当前成员在 [tripId] 的同行名单里是否隐藏了名字（hidden=1）。
  bool isTripCompanionHidden(String tripId) {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (me.isEmpty) return false;
    final row = tripParticipantRow(tripId, me);
    if (row == null || _isDeletedLocalRow(row)) return false;
    final h = row['hidden'];
    if (h is bool) return h;
    if (h is num) return h != 0;
    final s = (h ?? '').toString().trim().toLowerCase();
    return s == '1' || s == 'true';
  }

  /// 当前成员是否已「退出同行」（本人参与者行被软删，或 owner 自己的行 status=declined）。
  bool hasLeftTripCompanionship(String tripId) {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (me.isEmpty) return false;
    final row = tripParticipantRow(tripId, me);
    if (row == null) return false;
    if (_isDeletedLocalRow(row)) return true;
    return _isTripOwnerOf(tripId, me) &&
        normalizeTripParticipantStatus(row['status']) ==
            kTripParticipantDeclined;
  }

  /// 同行写操作统一入口：乐观写本地 + 入 outbox + 立即尝试 flush → 判定终态。
  /// - 仍为 failed（4xx 明确拒绝）→ 回滚本地快照：rolledBack；
  /// - 仍为 pending（未配置服务器 / 网络失败）→ 保留乐观值排队：queued；
  /// - 条目已出队 → 再核对本地行是否等于期望态：相等 = 送达成功 ok；不等 = 409
  ///   冲突被 outbox 用服务端行覆盖了本地（conflicted，已刷新为最新，不算成功）。
  Future<TripParticipantWriteResult> _writeTripParticipant(
    String tripId,
    String memberId, {
    Map<String, dynamic>? fields,
    bool delete = false,
    String? successMessage,
  }) async {
    final key = '$tripId|$memberId';
    final list = tripParticipants;
    final oldIndex = list.indexWhere(
      (e) => _rowKeyOf('trip-participants', e) == key,
    );
    final snapshot = oldIndex >= 0
        ? Map<String, dynamic>.from(list[oldIndex])
        : null;
    if (delete) {
      await deleteItem('trip-participants', key);
    } else {
      final payload = <String, dynamic>{
        'trip_id': tripId,
        'member_id': memberId,
        'updated_by': memberId,
        ...?fields,
      };
      await upsertLocalResource('trip-participants', payload);
    }
    if (isConfigured) {
      try {
        await flushOutbox(includeFailed: false);
      } catch (e) {
        debugPrint('同行操作立即同步失败（留在队列稍后重试）：$e');
      }
    }
    OutboxEntry? failed;
    OutboxEntry? pending;
    for (final e in outbox.entries) {
      if (e.resource != 'trip-participants' || e.id != key) continue;
      if (e.isFailed) failed ??= e;
      if (e.isPending) pending ??= e;
    }
    if (failed != null) {
      // 服务端明确拒绝：回滚本地乐观值（失败的队列条目留在 outbox 供手动重试/清理）。
      list.removeWhere((e) => _rowKeyOf('trip-participants', e) == key);
      if (snapshot != null) {
        final at = oldIndex < 0
            ? 0
            : (oldIndex > list.length ? list.length : oldIndex);
        list.insert(at, snapshot);
      }
      notifyListeners();
      await _saveCache();
      final reason = (failed.lastError ?? '').trim();
      return TripParticipantWriteResult(
        ok: false,
        rolledBack: true,
        message: '同步失败，已恢复原状态${reason.isEmpty ? '' : '：$reason'}',
      );
    }
    if (pending != null) {
      return const TripParticipantWriteResult(
        ok: false,
        queued: true,
        message: '已保存在本机，联网后会自动同步',
      );
    }
    // 条目已出队：核对本地行是否落到了期望态（送达成功 vs 409 冲突覆盖）。
    final after = tripParticipantRow(tripId, memberId);
    final bool satisfied;
    if (delete) {
      satisfied = after == null || _isDeletedLocalRow(after);
    } else {
      final wantStatus = normalizeTripParticipantStatus(fields?['status']);
      final wantHidden = tripFlagOn(fields?['hidden']);
      satisfied =
          after != null &&
          !_isDeletedLocalRow(after) &&
          normalizeTripParticipantStatus(after['status']) == wantStatus &&
          tripFlagOn(after['hidden']) == wantHidden;
    }
    if (satisfied) {
      return TripParticipantWriteResult(ok: true, message: successMessage);
    }
    return const TripParticipantWriteResult(
      ok: false,
      conflicted: true,
      message: '同行状态已被其他人更新，已刷新为最新状态，请确认后再试',
    );
  }

  /// 回应同行邀请：accept=true → status='confirmed'；false → status='declined'。
  /// 只能操作自己的参与者行；走 outbox，离线可排队，4xx 回滚并提示。
  Future<TripParticipantWriteResult> respondToTripInvitation(
    String tripId, {
    required bool accept,
  }) async {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (tripId.isEmpty || me.isEmpty) {
      return const TripParticipantWriteResult(
        ok: false,
        message: '尚未识别当前成员，无法回应邀请',
      );
    }
    return _writeTripParticipant(
      tripId,
      me,
      fields: <String, dynamic>{
        'status': accept ? kTripParticipantConfirmed : kTripParticipantDeclined,
        // 重新确认/拒绝时复位隐藏标记（复活的旧行不沿用 hidden=1）。
        'hidden': 0,
      },
      successMessage: accept ? '已确认参加' : '已回复：不参加',
    );
  }

  /// 本人已确认的行程：在同行名单中隐藏/显示我的名字（hidden=1/0）。
  /// 只影响别人看到的同行名单，不改 status，统计仍计入本人已确认的行程。
  Future<TripParticipantWriteResult> setTripCompanionHidden(
    String tripId,
    bool hidden,
  ) async {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (tripId.isEmpty || me.isEmpty) {
      return const TripParticipantWriteResult(ok: false, message: '尚未识别当前成员');
    }
    final existingRow = tripParticipantRow(tripId, me);
    final needsRow = existingRow == null || _isDeletedLocalRow(existingRow);
    return _writeTripParticipant(
      tripId,
      me,
      fields: <String, dynamic>{
        // owner 自己的行可能从未存在：插入自己的行时带上 confirmed（owner 天然已确认）。
        if (needsRow) 'status': kTripParticipantConfirmed,
        'hidden': hidden ? 1 : 0,
      },
      successMessage: hidden ? '已在同行名单中隐藏你的名字' : '已在同行名单中显示你的名字',
    );
  }

  /// 退出这次同行（不删除行程，保留其他同行人的贡献）：
  /// - 普通同行人：软删自己的参与者行（deleteItem → DELETE；服务端允许成员退出自己的行）；
  /// - 行程 owner：不能删自己的行程，也不该把自己从自己的足迹里抹掉——把自己的参与者
  ///   行写成 status='declined'（行程保留，仍显示在「我」并计入本人城市；只是不再作为
  ///   「一起去过」里的同行人）。之后可再调用 [respondToTripInvitation] 重新加入同行。
  Future<TripParticipantWriteResult> leaveTripCompanionship(
    String tripId,
  ) async {
    final me = (currentMember?['id'] ?? '').toString().trim();
    if (tripId.isEmpty || me.isEmpty) {
      return const TripParticipantWriteResult(ok: false, message: '尚未识别当前成员');
    }
    if (_isTripOwnerOf(tripId, me)) {
      return _writeTripParticipant(
        tripId,
        me,
        fields: <String, dynamic>{
          'status': kTripParticipantDeclined,
          'hidden': 0,
        },
        successMessage: '已退出同行（行程仍保留）',
      );
    }
    return _writeTripParticipant(
      tripId,
      me,
      delete: true,
      successMessage: '已退出这次同行',
    );
  }

  /// v1.7：把字段合并进当前成员的 member-settings（如 home_json 等），
  /// 本地立即生效并通知界面，已配置服务器时异步 upsert 到云端。
  Future<void> patchMemberSettings(Map<String, dynamic> fields) async {
    memberSettings = <String, dynamic>{...?memberSettings, ...fields};
    notifyListeners();
    if (isConfigured) {
      await client.upsertResource('member-settings', fields);
    }
  }

  // ---------------------------------------------------------------------------
  // v2.3 H11：首页偏好保存（两处编辑器与首页共用）
  // ---------------------------------------------------------------------------

  int _homePrefsSaveSeq = 0;
  String? _homePrefsSaveMember;

  /// 最近一次首页偏好保存的状态：本机已保存 / 待同步 / 已同步（见 [HomePrefsSavePhase]）。
  HomePrefsSavePhase homePrefsSavePhase = HomePrefsSavePhase.idle;

  /// 最近一次首页偏好远端保存失败的原因（成功或本地模式时清空）。
  String? homePrefsSaveError;

  /// v2.3 H11：保存首页偏好。先写本机并通知界面；已配置服务器时再异步 upsert。
  /// - 返回 false：尚未识别当前成员（不写本机、不发远端）；否则返回 true
  ///   （本机已接受；远端失败时状态为 [HomePrefsSavePhase.pending]）。
  /// - 远端失败：保留本机最新草稿值，调用方提示「本机已保存 · 待同步」并可重试。
  /// - 并发：每次调用递增序号；只有最新一次调用能更新状态或落到 synced，
  ///   旧回包既不写回 memberSettings，也不覆盖新布局；取消不调用本方法。
  Future<bool> updateHomePrefs(Map<String, dynamic> fields) async {
    final memberId = (currentMember?['id'] ?? '').toString();
    if (memberId.trim().isEmpty) return false;
    final seq = ++_homePrefsSaveSeq;
    _homePrefsSaveMember = memberId;
    memberSettings = <String, dynamic>{...?memberSettings, ...fields};
    if (!isConfigured) {
      homePrefsSavePhase = HomePrefsSavePhase.synced;
      homePrefsSaveError = null;
      notifyListeners();
      return true;
    }
    homePrefsSavePhase = HomePrefsSavePhase.localSaved;
    homePrefsSaveError = null;
    notifyListeners();
    try {
      await client.upsertResource('member-settings', fields);
    } catch (e) {
      if (seq != _homePrefsSaveSeq) return true; // 已被更新的保存取代
      homePrefsSavePhase = HomePrefsSavePhase.pending;
      homePrefsSaveError = e.toString();
      notifyListeners();
      return true;
    }
    if (seq != _homePrefsSaveSeq) return true; // 旧回包：不覆盖新布局状态
    final sameMember =
        (currentMember?['id'] ?? '').toString() == _homePrefsSaveMember;
    if (sameMember) {
      homePrefsSavePhase = HomePrefsSavePhase.synced;
      homePrefsSaveError = null;
      notifyListeners();
    }
    return true;
  }

  // ===== 回收站 =====

  /// 拉取回收站列表；失败只打日志并返回 false（保留已有 recycleItems）。
  Future<bool> loadRecycleBin() async {
    if (!isConfigured) return false;
    try {
      final res = await client.listRecycleBin();
      final rawItems = res['items'];
      final items = <Map<String, dynamic>>[];
      if (rawItems is List) {
        for (final raw in rawItems.whereType<Map>()) {
          final m = Map<String, dynamic>.from(raw);
          if (m['deleted_at'] == null && m['deletedAt'] != null) {
            m['deleted_at'] = m['deletedAt'];
          }
          items.add(m);
        }
      }
      recycleItems = items;
      notifyListeners();
      return true;
    } catch (e) {
      debugPrint('加载回收站失败：$e');
      return false;
    }
  }

  /// 恢复回收站条目：调用恢复接口后增量同步该资源并刷新回收站列表。
  Future<void> restoreItem(String resource, String id) async {
    await client.restoreResource(resource, id);
    await syncResource(resource);
    recycleItems.removeWhere(
      (e) => e['resource']?.toString() == resource && e['id']?.toString() == id,
    );
    notifyListeners();
    await _saveCache();
  }

  Future<void> generateBriefingForCurrentRegion() async {
    if (!isConfigured) return;
    // 每次刷新发一个递增序号：地区连续切换时，晚返回的旧请求直接丢弃，不覆盖新地区结果
    final seq = ++_briefingSeq;
    final gen = _sessionGen;
    final target = region;
    isGeneratingBriefing = true;
    lastError = null;
    notifyListeners();
    try {
      final res = await client.generateBriefing(
        city: target.cityQuery,
        province: target.province,
        district: target.district.isEmpty ? null : target.district,
        includeAiDeals: showAiDeals,
        customTopics: customBriefingTopics,
        customUrls: customBriefingUrls,
        newsCount: briefingNewsCount,
        force: true,
      );
      if (seq != _briefingSeq || gen != _sessionGen) return;
      final nextBrief = res['briefing'] as Map<String, dynamic>?;
      if (nextBrief != null) nextBrief['_client_region'] = target.label;
      briefing = nextBrief;
      await _saveCache();
    } catch (e) {
      if (seq != _briefingSeq || gen != _sessionGen) return;
      lastError = e.toString();
      rethrow;
    } finally {
      if (seq == _briefingSeq && gen == _sessionGen) {
        isGeneratingBriefing = false;
        notifyListeners();
      }
    }
  }

  // --- 待办操作 ---
  Future<void> addTodo(
    String title, {
    bool isTopFocus = false,
    String? dueDate,
    String? courseId,
    String? goalId,
  }) async {
    final row = {
      'id': _uuid.v4(),
      'title': title.trim(),
      'source_type': 'manual',
      'is_top_focus': isTopFocus ? 1 : 0,
      'due_date': ?dueDate,
      'course_id': ?courseId,
      'goal_id': ?goalId,
      'is_completed': 0,
    };
    await _optimisticUpsert('todos', row);
  }

  Future<void> toggleTodo(Map<String, dynamic> todo) async {
    final next = (todo['is_completed'] == 1) ? 0 : 1;
    await _optimisticUpsert('todos', {'id': todo['id'], 'is_completed': next});
  }

  Future<void> deleteItem(String resource, String id) async {
    _noteLocalWrite(resource);
    if (resource == 'messages') {
      // 删除标记优先于旧回包：让在途刷新失效，并清掉本机待发记录。
      _messagesRefreshSeq++;
      _pinsInFlight.remove(id);
      _localSendOrder.remove(id);
      final q = _currentChatQueue;
      if (q != null && q.byId(id) != null) {
        if (_chatInFlight.contains(id)) _chatCancelled.add(id);
        await q.remove(id);
      }
    }
    // 乐观移除本地列表项并持久化，删除操作入 outbox 后后台发送（失败等待重试/冲突回滚）。
    final list = _listForResource(resource);
    list?.removeWhere(
      (e) => _rowKeyOf(resource, e) == id || e['id']?.toString() == id,
    );
    notifyListeners();
    await _saveCache();
    await outbox.enqueueDelete(resource, id);
    _flushOutboxInBackground();
  }

  Future<void> addQuickExpenseTemplate({
    required String label,
    required String category,
    required double amount,
  }) async {
    quickExpenseTemplates = [
      ...quickExpenseTemplates,
      {'label': label.trim(), 'category': category.trim(), 'amount': amount},
    ];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'quick_expense_templates',
      jsonEncode(quickExpenseTemplates),
    );
    notifyListeners();
  }

  Future<void> removeQuickExpenseTemplate(int index) async {
    if (index < 0 || index >= quickExpenseTemplates.length) return;
    final copy = [...quickExpenseTemplates]..removeAt(index);
    quickExpenseTemplates = copy;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'quick_expense_templates',
      jsonEncode(quickExpenseTemplates),
    );
    notifyListeners();
  }

  // --- 目标操作 ---
  Future<void> addGoal({
    required String title,
    required String goalType,
    required double targetValue,
    String unit = '',
  }) async {
    await _optimisticUpsert('goals', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'goal_type': goalType,
      'target_value': targetValue,
      'unit': unit.trim(),
      'status': 'active',
    });
  }

  // --- 收集箱操作（支持文字、网页链接与附图） ---
  Future<void> addInbox(String content, {String? imageUrl, String? url}) async {
    final clean = content.trim();
    final extractedUrl = url?.trim().isNotEmpty == true
        ? url!.trim()
        : RegExp(r'https?://[^\s]+').firstMatch(clean)?.group(0);
    final kind = (imageUrl != null && imageUrl.isNotEmpty)
        ? 'image_ref'
        : (extractedUrl != null ? 'link' : 'text');
    await _optimisticUpsert('inbox', {
      'id': _uuid.v4(),
      'content': clean.isEmpty
          ? (imageUrl != null ? '[图片收集]' : (extractedUrl ?? ''))
          : clean,
      'source': 'manual',
      'kind': kind,
      'organize_status':
          kInboxOrganizeStatusValues[InboxOrganizeStatus.pending],
      'image_url': ?imageUrl,
      'url': ?extractedUrl,
    });
  }

  // --- 记账操作 ---
  Future<void> addTransaction({
    required double amount,
    required String type,
    required String category,
    String note = '',
    String? occurredAt,
  }) async {
    if (!amount.isFinite || amount <= 0) throw ArgumentError('金额必须大于零');
    // 金额先规范为整数分（round(amount*100)）再落库，避免 0.1+0.2 这类浮点误差。
    final cents = toCents(amount);
    if (cents <= 0) throw ArgumentError('金额必须大于零');
    DateTime occurred = DateTime.now();
    if (occurredAt != null && occurredAt.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(occurredAt.trim());
      if (parsed == null ||
          parsed.toIso8601String().substring(0, 10) != occurredAt.trim()) {
        throw ArgumentError('日期无效');
      }
      {
        // AI 给出的是自然日 YYYY-MM-DD；落在当地正午，避免时区换算后跨天
        occurred = DateTime(parsed.year, parsed.month, parsed.day, 12);
      }
    }
    await _optimisticUpsert('transactions', {
      'id': _uuid.v4(),
      'amount': fromCents(cents),
      'type': type,
      'category': category.trim(),
      'note': note.trim(),
      'source': 'manual',
      'confirm_status': 'confirmed',
      'occurred_at': occurred.toUtc().toIso8601String(),
    });
  }

  // --- 手动录入昨日作息与屏幕（兜底） ---
  Future<void> saveDailyMetric({
    required String metricDate,
    int? sleepMinutes,
    int? screenMinutes,
  }) async {
    final ownerId = currentMember?['id']?.toString() ?? '';
    await _optimisticUpsert('metrics', {
      'id': '$ownerId|$metricDate',
      'metric_date': metricDate,
      'sleep_duration_min': ?sleepMinutes,
      'screen_time_min': ?screenMinutes,
      'source': 'manual',
    });
  }

  // --- 订阅/证件/足迹快捷新增 ---
  Future<void> addSubscription({
    required String name,
    required double amount,
    required String billingCycle,
    required String nextBillingDate,
  }) async {
    await _optimisticUpsert('subscriptions', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'amount': normalizeAmount(amount),
      'billing_cycle': billingCycle,
      'next_billing_date': nextBillingDate,
    });
  }

  /// 新增一条足迹，返回新行程 id（相册回填需用它挂照片回忆）。
  Future<String> addTrip({
    required String cityName,
    String province = '',
    required String startDate,
    String endDate = '',
    String notes = '',
    double? lat,
    double? lng,
  }) async {
    final id = _uuid.v4();
    await _optimisticUpsert('trips', <String, dynamic>{
      'id': id,
      'city_name': cityName.trim(),
      'province': province.trim(),
      'start_date': startDate,
      'notes': notes.trim(),
      if (endDate.trim().isNotEmpty) 'end_date': endDate.trim(),
      'lat': ?lat,
      'lng': ?lng,
    });
    return id;
  }

  /// 编辑一条已有足迹（保留原 id，走同一套 upsert 同步）。
  ///
  /// v1.7 乐观锁：更新已有行程时带上当前行的 `rev`（缺省 1）。若其他成员/设备已先
  /// 更新，服务端返回 409 `rev_conflict`，由 outbox 冲突处理用服务端当前行刷新本地
  /// （与 trip_editor_sheet 编辑行程带 rev 的行为一致）。
  Future<void> updateTrip(
    Map<String, dynamic> trip, {
    required String cityName,
    String province = '',
    required String startDate,
    String endDate = '',
    String notes = '',
    double? lat,
    double? lng,
  }) async {
    final rawRev = trip['rev'];
    final rev = rawRev is num
        ? rawRev.toInt()
        : int.tryParse((rawRev ?? '').toString().trim()) ?? 1;
    final patch = <String, dynamic>{
      'id': trip['id'].toString(),
      'city_name': cityName.trim(),
      'province': province.trim(),
      'start_date': startDate,
      'notes': notes.trim(),
      'end_date': endDate.trim().isEmpty ? null : endDate.trim(),
      'rev': rev,
      'lat': ?lat,
      'lng': ?lng,
    };
    // 没有定位到坐标的旧记录：不能凭空覆盖已有经纬度，能保留就保留。
    if (lat == null && lng == null) {
      patch['lat'] = trip['lat'];
      patch['lng'] = trip['lng'];
    }
    await _optimisticUpsert('trips', patch);
  }

  Future<void> addAsset({
    required String name,
    required double purchasePrice,
    required String purchaseDate,
    int? usefulLifeMonths,
    double? salvageValue,
    String depreciationMethod = 'straight_line',
    String? warrantyExpiry,
    int? warrantyRemindDays,
    String? warrantyNotes,
  }) async {
    await _optimisticUpsert('assets', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'purchase_price': purchasePrice,
      'purchase_date': purchaseDate,
      'useful_life_months': ?usefulLifeMonths,
      'salvage_value': ?salvageValue,
      'status': 'active',
      'depreciation_method': depreciationMethod,
      'warranty_expiry': ?warrantyExpiry,
      'warranty_remind_days': ?warrantyRemindDays,
      'warranty_notes': ?warrantyNotes,
    });
  }

  static const String _kSharePendingDraftKey = 'share_pending_draft_v1';

  /// 分享草稿是否已满足安全消费的前置条件：
  /// 服务器已配置、身份已确认（/api/me 或离线记住的确认身份），
  /// 当前读写分区与确认身份一致，且 outbox 已绑定到该分区的 scoped key（不是旧全局 / boundEmpty）。
  ///
  /// 未确认（冷启动 / 保存连接后等待 /api/me / 切号窗口）时为 false：
  /// 此时绝不读取原生草稿，草稿保留在原生持久队列里等待确认后再消费。
  bool get canConsumeSharedText {
    final id = confirmedIdentity;
    if (!isConfigured || id == null) return false;
    if (accountScopeKey.isEmpty || accountScopeKey != id.scopeKey) return false;
    // scopeKey 已含归一化入口；再核一次当前 serverUrl，避免连接已改而身份还停在旧入口。
    final base = AccountScope.normalizeServerUrl(serverUrl);
    if (base.isEmpty || base != id.baseUrl) return false;
    if (outbox.isBoundEmpty) return false;
    final scopedKey = AccountScope.scopedKey(kOutboxPrefsKey, accountScopeId);
    return outbox.storageKey == scopedKey;
  }

  /// 可供监听器判断「就绪分区」的键：null 表示身份未确认 / 分区未绑定，此时禁止消费分享。
  String? get shareReadyScopeKey =>
      canConsumeSharedText ? accountScopeKey : null;

  Map<String, dynamic>? _readPendingShareDraft(
    SharedPreferences prefs,
    String scopeId,
  ) {
    try {
      final raw = ScopedPrefs(prefs, scopeId).getString(_kSharePendingDraftKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final record = Map<String, dynamic>.from(decoded);
      final id = record['id']?.toString() ?? '';
      final text = record['text']?.toString() ?? '';
      if (id.isEmpty || text.trim().isEmpty) return null;
      return record;
    } catch (_) {
      return null;
    }
  }

  /// 写入/清除本机分享草稿记录。始终写开始时捕获的原分区，切号后不会串到新账号分区。
  Future<void> _writePendingShareDraft(
    SharedPreferences prefs,
    String scopeId,
    Map<String, dynamic>? record,
  ) async {
    final scoped = ScopedPrefs(prefs, scopeId);
    if (record == null) {
      await scoped.remove(_kSharePendingDraftKey);
    } else {
      await scoped.setString(_kSharePendingDraftKey, jsonEncode(record));
    }
  }

  bool _shareScopeStillReady(String scopeKey, int gen) =>
      _sessionGen == gen && accountScopeKey == scopeKey && canConsumeSharedText;

  /// 从指定分区的 cache_inbox 中移除这一条（保存失败回滚用；只动原分区，不影响新账号）。
  Future<void> _scrubSharedRowFromCache(
    SharedPreferences prefs,
    String scopeId,
    String id,
  ) async {
    try {
      final key = AccountScope.scopedKey('cache_inbox', scopeId);
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final before = decoded.length;
      final kept = decoded
          .where((e) => !(e is Map && e['id']?.toString() == id))
          .toList();
      if (kept.length != before) {
        await prefs.setString(key, jsonEncode(kept));
      }
    } catch (e) {
      debugPrint('回滚分享缓存失败：$e');
    }
  }

  /// 把一条分享草稿落到 inbox + 缓存 + outbox（可失败、可按同一 id 重试）。
  ///
  /// 任一步抛异常时回滚内存 inbox 行、原分区缓存里的这一行、以及可能只进了内存的 outbox 条目；
  /// 原生草稿此时尚未 ack，因此稍后可以原样重试，且重试/续做只会得到同一条（id 稳定）。
  Future<void> _persistSharedTextToInbox({
    required String id,
    required String rawText,
    required String scopeKey,
    required int gen,
  }) async {
    final text = rawText.trim();
    if (text.isEmpty) return;
    final isLink = text.contains('http://') || text.contains('https://');
    final row = <String, dynamic>{
      'id': id,
      'content': text,
      'source': 'share',
      'kind': isLink ? 'link' : 'text',
      'organize_status':
          kInboxOrganizeStatusValues[InboxOrganizeStatus.pending],
    };
    if (!_shareScopeStillReady(scopeKey, gen)) {
      throw StateError('账号分区已切换，分享草稿保留待重试');
    }
    final list = inbox;
    final idx = list.indexWhere((e) => e['id']?.toString() == id);
    final previous = idx >= 0 ? Map<String, dynamic>.from(list[idx]) : null;
    final inserted = idx < 0;
    if (inserted) {
      list.insert(0, Map<String, dynamic>.from(row));
    } else {
      list[idx] = {...list[idx], ...row};
    }
    _noteLocalWrite('inbox');
    _bumpDataChangeTick();
    notifyListeners();

    final scopeId = AccountScope.scopeIdOf(scopeKey);
    final outboxKey = AccountScope.scopedKey(kOutboxPrefsKey, scopeId);
    try {
      // 只写 inbox 一个缓存 key（不整库落盘）：缩小失败面，也更快。
      await _saveCache(resources: const {'inbox'});
      if (!_shareScopeStillReady(scopeKey, gen) ||
          outbox.isBoundEmpty ||
          outbox.storageKey != outboxKey) {
        throw StateError('账号分区已切换，分享草稿保留待重试');
      }
      // 上次尝试已入队（例如进程在 ack 前被杀）时不再追加同一条 upsert。
      final alreadyQueued = outbox.entries.any(
        (e) =>
            e.isPending &&
            e.op == OutboxEntry.opUpsert &&
            e.resource == 'inbox' &&
            e.id == id,
      );
      if (!alreadyQueued) {
        await outbox.enqueueUpsert('inbox', id, row);
      }
    } catch (e) {
      // 1) 回滚内存 inbox 行（若分区已切走，当前 inbox 已是新账号列表，不能动）。
      if (accountScopeKey == scopeKey) {
        final cur = inbox;
        final at = cur.indexWhere((x) => x['id']?.toString() == id);
        if (inserted) {
          if (at >= 0) cur.removeAt(at);
        } else if (at >= 0 && previous != null) {
          cur[at] = previous;
        }
        _noteLocalWrite('inbox');
        _bumpDataChangeTick();
        notifyListeners();
      }
      // 2) 回滚原分区缓存里的这一行（只删本 id；写失败时忽略，重试仍按同 id 覆盖）。
      //    outbox.enqueueUpsert 持久化失败时已自行回滚内存并尽力恢复缓存，这里不再 attach。
      try {
        final prefs = await SharedPreferences.getInstance();
        await _scrubSharedRowFromCache(prefs, scopeId, id);
      } catch (_) {}
      debugPrint('分享入箱失败，草稿保留待重试：$e');
      rethrow;
    }
    _flushOutboxInBackground();
  }

  Future<({String id, String text})?> _finishPendingShareDraft({
    required SharedPreferences prefs,
    required String scopeId,
    required Map<String, dynamic> record,
    required String scopeKey,
    required int gen,
  }) async {
    final id = record['id']?.toString() ?? '';
    final text = record['text']?.toString() ?? '';
    final draftId = record['draftId']?.toString() ?? '';
    if (id.isEmpty || text.trim().isEmpty) return null;
    if (record['done'] == true) {
      // 上次已成功写入 inbox/outbox，只差 ack 原生：只补 ack，绝不重复入库 / 入队 / 提示。
      final acked = await NativeBridge.ackSharedDraft(draftId);
      if (!acked) return null;
      try {
        await _writePendingShareDraft(prefs, scopeId, null);
      } catch (e) {
        debugPrint('清理分享本机草稿记录失败：$e');
      }
      return null;
    }
    await _persistSharedTextToInbox(
      id: id,
      rawText: text,
      scopeKey: scopeKey,
      gen: gen,
    );
    // 保存已提交：先记 done，再 ack 原生；两步之间被杀，重启只补 ack，不会再建第二条。
    record['done'] = true;
    try {
      await _writePendingShareDraft(prefs, scopeId, record);
    } catch (e) {
      debugPrint('标记分享草稿已入箱失败：$e');
    }
    final acked = await NativeBridge.ackSharedDraft(draftId);
    if (!acked) return null;
    try {
      await _writePendingShareDraft(prefs, scopeId, null);
    } catch (e) {
      debugPrint('清理分享本机草稿记录失败：$e');
    }
    return (id: id, text: text.trim());
  }

  /// 兼容旧调用：返回分享文本。
  Future<String?> consumeSharedTextToInbox() async =>
      (await consumeSharedTextToInboxWithId())?.text;

  /// 新路径：保存后同时返回本地条目 id；冷启动与热启动都由监听器串行消费。
  ///
  /// 两阶段 / 可回滚：
  /// 1. 只有 [canConsumeSharedText]（身份已确认、分区与 outbox 绑定一致）才允许读取原生草稿；
  /// 2. 先 peek（不清原生），把草稿登记到当前分区的本机 pending 记录（稳定 id），再写 inbox/缓存/outbox；
  /// 3. 任一步失败：回滚内存/缓存/outbox 并抛出（watcher 捕获），原生草稿保留；
  /// 4. 成功后记录 done=true 并 ack 原生，最后删除本机 pending 记录；中途任何时刻被杀，
  ///    重启后按 pending 记录 / 原生草稿续做，同一条不会生成第二条。
  Future<({String id, String text})?> consumeSharedTextToInboxWithId() async {
    if (!canConsumeSharedText) return null;
    final scopeKey = accountScopeKey;
    final scopeId = accountScopeId;
    final gen = _sessionGen;
    final prefs = await SharedPreferences.getInstance();
    if (!_shareScopeStillReady(scopeKey, gen)) return null;

    // 1) 先续做上次没完成的草稿（已保存待 ack / 保存失败待重试），不被原生草稿再次读成新事件。
    final pending = _readPendingShareDraft(prefs, scopeId);
    if (pending != null) {
      return _finishPendingShareDraft(
        prefs: prefs,
        scopeId: scopeId,
        record: pending,
        scopeKey: scopeKey,
        gen: gen,
      );
    }

    // 2) peek 原生持久草稿（不清）；旧原生/旧测试桩自动退回一次性 consume。
    final draft = await NativeBridge.peekSharedDraft();
    if (draft == null || draft.text.trim().isEmpty) return null;
    if (!_shareScopeStillReady(scopeKey, gen)) return null;

    // 原生草稿 id 直接作为 inbox 条目 id：同一草稿无论重试多少次都只会有一条。
    final rowId = draft.id.isNotEmpty ? draft.id : _uuid.v4();
    final record = <String, dynamic>{
      'id': rowId,
      'text': draft.text,
      'draftId': draft.id,
      'done': false,
    };
    try {
      await _writePendingShareDraft(prefs, scopeId, record);
    } catch (e) {
      // 登记失败不阻断：新版原生草稿仍在，下次还能 peek 到；旧原生本次只能尽力保存。
      debugPrint('登记分享草稿失败：$e');
    }
    return _finishPendingShareDraft(
      prefs: prefs,
      scopeId: scopeId,
      record: record,
      scopeKey: scopeKey,
      gen: gen,
    );
  }

  Future<void> addCertificate({
    required String name,
    required String expiryDate,
    String certType = '证件/保单',
    int remindDaysBefore = 30,
  }) async {
    await _optimisticUpsert('certificates', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'cert_type': certType.trim(),
      'expiry_date': expiryDate.trim(),
      'remind_days_before': remindDaysBefore,
    });
  }

  Future<void> confirmTransaction(Map<String, dynamic> tx) async {
    final id = tx['id']?.toString().trim() ?? '';
    // 新服务：原子条件确认（本人、未删、仍待确认、版本一致、非疑似重复）。
    // 旧服务（404/405）或网络异常时回退原有乐观写入 + 发件箱链路，逐笔确认保持可用。
    if (id.isNotEmpty && isConfigured) {
      try {
        final res = await client.confirmLedgerTransaction(
          id,
          expectedUpdatedAt: (tx['updated_at'] ?? '').toString(),
        );
        await _optimisticUpsert('transactions', {
          'id': id,
          'confirm_status': 'confirmed',
          if (res['updated_at'] != null) 'updated_at': res['updated_at'],
        });
        unawaited(refreshReconcileLight());
        return;
      } on ApiException catch (e) {
        // 401/403 鉴权失败与 409 冲突直接抛出，由页面提示真实原因，不能静默重放。
        if (e.statusCode == 401 ||
            e.statusCode == 403 ||
            e.statusCode == 409) {
          rethrow;
        }
        // 400/404/405（旧服务无此路由）或 5xx：退回原有链路。
      } catch (_) {
        // 网络异常/超时：保留原离线队列兜底。
      }
    }
    await _optimisticUpsert('transactions', {
      'id': tx['id'],
      'confirm_status': 'confirmed',
    });
    if (isConfigured) {
      unawaited(refreshReconcileLight());
    }
  }

  Future<String> captureYesterdayScreenTime() async {
    final hasPerm = await NativeBridge.hasUsagePermission();
    if (!hasPerm) {
      await NativeBridge.openUsageSettings();
      return '请先在系统设置中授予 LifeOS「使用情况访问权限」，授权后再点一次采集';
    }
    final stats = await NativeBridge.getYesterdayScreenStats();
    if (stats == null) return '未读取到昨日屏幕统计';
    final ownerId = currentMember?['id']?.toString() ?? '';
    final date = stats['metric_date'].toString();
    final mins = (stats['screen_time_min'] as num?)?.toInt() ?? 0;
    await _optimisticUpsert('metrics', {
      'id': '$ownerId|$date',
      'metric_date': date,
      'screen_time_min': mins,
      'top_apps_json': stats['top_apps_json'],
      'source': 'auto',
    });
    return '已采集 $date 屏幕时长：${(mins / 60).toStringAsFixed(1)} 小时';
  }

  // ===== v1.9：本机待核对通知（review_queue_json）与 AI 文本兜底 =====

  /// 启动时恢复本机待核对缓存（按当前账号分区；不阻塞首帧、失败静默）。
  /// v2.3 B1/B3：过滤「待原生移除」记录（已入账/已忽略但 ack 未完成的通知绝不重现）；
  /// 恢复期间切人/会话变化时丢弃迟到结果，不把它写进新成员快照。
  Future<void> _restorePaymentReviewCache() async {
    final gen = _sessionGen;
    final memberAtStart = currentMember?['id']?.toString() ?? '';
    try {
      final cached = await _loadPaymentReviewCacheScoped();
      if (cached.isEmpty) return;
      final pendingAck = await loadPendingReviewAckIds();
      if (gen != _sessionGen ||
          memberAtStart != (currentMember?['id']?.toString() ?? '')) {
        return;
      }
      final visible = cached
          .where((r) => !pendingAck.contains(paymentReviewIdOf(r)))
          .toList();
      if (visible.isEmpty) return;
      final merged = mergePaymentReviews(paymentReviews, visible);
      paymentReviews = merged;
      notifyListeners();
    } catch (_) {
      // ignore
    }
  }

  /// 本机待核对缓存（按当前分区读写；未确认分区时与旧版全局 key 完全一致）。
  Future<List<Map<String, dynamic>>> _loadPaymentReviewCacheScoped() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = _prefsFor(prefs).getString(kPaymentReviewsCacheKey);
      if (raw == null || raw.trim().isEmpty) return const [];
      return normalizePaymentReviews(raw);
    } catch (_) {
      return const [];
    }
  }

  Future<void> _savePaymentReviewCacheScoped(
    List<Map<String, dynamic>> reviews,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _prefsFor(prefs)
          .setString(kPaymentReviewsCacheKey, jsonEncode(reviews));
    } catch (_) {
      // ignore
    }
  }

  /// 拉取原生待核对队列并与本机缓存合并、持久化、通知界面；返回本次新增条数。
  /// v2.3 B1/B3：先只重试历史未完成的原生移除（只 ack 不再写账）；再合并新队列；
  /// 迟到的响应（切人/会话变化/被更新的同步取代）直接丢弃，不污染当前成员快照。
  Future<int> syncPendingPaymentReviews() async {
    final gen = _sessionGen;
    final memberAtStart = currentMember?['id']?.toString() ?? '';
    bool sameScope() =>
        gen == _sessionGen &&
        memberAtStart == (currentMember?['id']?.toString() ?? '');
    final seq = ++_paymentReviewSyncSeq;
    final beforeIds = paymentReviews
        .map((e) => paymentReviewIdOf(e))
        .where((id) => id.isNotEmpty)
        .toSet();
    await _retryPendingReviewAcks(sameScope: sameScope);
    if (!sameScope() || seq != _paymentReviewSyncSeq) return 0;
    List<Map<String, dynamic>> loaded;
    try {
      loaded = await paymentReviewApi.loadLocalReviews();
    } catch (_) {
      return 0;
    }
    if (!sameScope() || seq != _paymentReviewSyncSeq) return 0;
    Set<String> pendingAck;
    try {
      pendingAck = await loadPendingReviewAckIds();
    } catch (_) {
      pendingAck = const <String>{};
    }
    if (!sameScope() || seq != _paymentReviewSyncSeq) return 0;
    final visible = loaded
        .where((r) => !pendingAck.contains(paymentReviewIdOf(r)))
        .toList();
    final merged = mergePaymentReviews(paymentReviews, visible);
    paymentReviews = merged;
    await _savePaymentReviewCacheScoped(merged);
    notifyListeners();
    var added = 0;
    for (final r in merged) {
      final id = paymentReviewIdOf(r);
      if (id.isNotEmpty && !beforeIds.contains(id)) added++;
    }
    if (added > 0) await _refreshPendingReviewReminderAfterChange();
    return added;
  }

  /// v2.3 B3：严格 ack（原生失败会抛出，调用方据此保留「待移除」记录）。
  Future<void> _ackPaymentReviewStrict(String id) async {
    final api = paymentReviewApi;
    if (api is NativePaymentReviewAckStrict) {
      await (api as NativePaymentReviewAckStrict).ackReviewStrict(id);
    } else {
      await api.ackReview(id);
    }
  }

  /// v2.3 B3：入账/忽略已落本地后移除原生队列项；失败只保留待移除记录，绝不回滚账目或让卡片重现。
  Future<bool> _ackAfterHandled(String id) async {
    if (_paymentReviewAckRetrying.contains(id)) return false;
    _paymentReviewAckRetrying.add(id);
    notifyListeners();
    try {
      await _ackPaymentReviewStrict(id);
      await removePendingReviewAck(id);
      return true;
    } catch (_) {
      // 原生移除失败：待移除记录已持久化，下次同步只重试 ack（不再写账）。
      return false;
    } finally {
      _paymentReviewAckRetrying.remove(id);
      notifyListeners();
    }
  }

  /// v2.3 B3：重试所有「已入账/已忽略但原生未确认移除」的记录——只 ack，不再写账。
  Future<void> _retryPendingReviewAcks({
    required bool Function() sameScope,
    String? onlyId,
  }) async {
    List<Map<String, dynamic>> entries;
    try {
      entries = await loadPendingReviewAckEntries();
    } catch (_) {
      return;
    }
    for (final e in entries) {
      if (!sameScope()) return;
      final id = (e['review_id'] ?? '').toString().trim();
      if (id.isEmpty) continue;
      if (onlyId != null && id != onlyId) continue;
      if (_paymentReviewAckRetrying.contains(id)) continue;
      _paymentReviewAckRetrying.add(id);
      var ok = false;
      try {
        await _ackPaymentReviewStrict(id);
        ok = true;
      } catch (_) {
        ok = false;
      } finally {
        _paymentReviewAckRetrying.remove(id);
      }
      if (ok) {
        await removePendingReviewAck(id);
        if (sameScope()) {
          _removeLocalPaymentReview(id);
          await _savePaymentReviewCacheScoped(paymentReviews);
          notifyListeners();
        }
      }
    }
  }

  /// v2.3 B4：统一待核对清单变化后刷新 20:30 提醒（仅在用户已开启过提醒=存在 notify_prefs_json 时）。
  /// 归零后 planReminders 不再产出 pending-review 项，setReminders 整体替换 → 取消提醒。
  Future<void> _refreshPendingReviewReminderAfterChange() async {
    if (memberSettings?['notify_prefs_json'] == null) return;
    try {
      await scheduleReminders();
    } catch (_) {
      // ignore
    }
  }

  void _removeLocalPaymentReview(String id) {
    paymentReviews = paymentReviews
        .where((r) => paymentReviewIdOf(r) != id)
        .toList();
  }

  /// 确认一条本机待核对通知并入账：校验金额/方向 → 写 transactions（confirmed、去重键幂等）→
  /// ack 原生队列 → 从本机待核对列表与缓存移除。去重冲突（已有同一账目）时同样 ack 并移除。
  ///
  /// v2.3 B2：最终入账字段全部由调用方确认后的表单传入——`type`（expense/income 方向）、
  /// `kind`（payment/transfer/red_packet/refund/auto_debit；transfer 不计收支）、
  /// `amount`、`category`、`occurredAt`（发生时间）；不再只沿用原通知的 kind。
  /// v2.3 B3：同一 review 提交加互斥锁（连点/并发只执行一次）；去重键以 review_id 稳定生成
  /// （`<member>|review:<id>`——同一通知重试幂等，同额不同通知互不覆盖）；保存成功后先持久化
  /// 「待原生移除」再移出本地并尝试 ack；ack 失败只保留待移除记录，下次同步仅重试 ack。
  Future<void> resolvePaymentReview(
    String reviewId, {
    required double amount,
    required String type,
    String? kind,
    String? category,
    String? note,
    String? categorySource,
    DateTime? occurredAt,
  }) async {
    final id = reviewId.trim();
    if (id.isEmpty) throw ArgumentError('缺少待核对通知编号');
    if (!amount.isFinite || amount <= 0) throw ArgumentError('金额必须大于零');
    if (type != 'expense' && type != 'income') {
      throw ArgumentError('方向必须为 expense 或 income');
    }
    const allowedTxnKinds = {
      'payment',
      'transfer',
      'red_packet',
      'refund',
      'auto_debit',
    };
    final cleanKindIn = kind?.trim().toLowerCase() ?? '';
    if (cleanKindIn.isNotEmpty && !allowedTxnKinds.contains(cleanKindIn)) {
      throw ArgumentError('未知记账类型');
    }
    // v2.3 B3：提交互斥锁——同一条通知在保存/ack 完成前重复点击只执行第一次。
    if (!_paymentReviewSubmitLocks.add(id)) return;
    final gen = _sessionGen;
    final memberAtStart = currentMember?['id']?.toString() ?? '';
    bool sameScope() =>
        gen == _sessionGen &&
        memberAtStart == (currentMember?['id']?.toString() ?? '');
    try {
      Map<String, dynamic>? review;
      for (final r in paymentReviews) {
        if (paymentReviewIdOf(r) == id) {
          review = r;
          break;
        }
      }
      final reviewKind = (review?['kind'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final finalKind = cleanKindIn.isNotEmpty
          ? cleanKindIn
          : (allowedTxnKinds.contains(reviewKind) ? reviewKind : null);
      final dedupKey = 'review:$id';
      final titleRaw = (review?['title'] ?? '').toString().trim();
      final summaryRaw = (review?['raw_summary'] ?? '').toString().trim();
      final title = titleRaw.isNotEmpty
          ? titleRaw
          : (summaryRaw.isNotEmpty ? summaryRaw : '本机通知');
      final reviewOccurred = (review?['occurred_at'] ?? '').toString().trim();
      final occurredRaw = occurredAt != null
          ? occurredAt.toUtc().toIso8601String()
          : reviewOccurred;
      final occurredAtText =
          occurredRaw.isNotEmpty && DateTime.tryParse(occurredRaw) != null
          ? occurredRaw
          : null;
      final cleanCategory = category?.trim() ?? '';
      final cleanNote = note?.trim() ?? '';
      // v2.0：AI 识别回填来源记为 llm，其余（人工确认/改分类）记为 user
      final sourceHint = (categorySource ?? review?['category_source'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final resolvedSource = sourceHint == 'llm' ? 'llm' : 'user';
      final payload = <String, dynamic>{
        'amount': amount,
        'type': type,
        'category': cleanCategory.isNotEmpty
            ? cleanCategory
            : (finalKind == 'transfer' ? '转账' : '其他'),
        'category_source': resolvedSource,
        if (finalKind != null) 'kind': finalKind,
        'note': cleanNote.isNotEmpty ? cleanNote : '待核对通知 · $title',
        'source': 'auto_notification',
        'dedup_hash': '$memberAtStart|$dedupKey',
        'confirm_status': 'confirmed',
        if (occurredAtText != null) 'occurred_at': occurredAtText,
      };
      try {
        await saveTransaction(payload);
      } catch (e) {
        final isDedupConflict =
            e is ApiException &&
            e.statusCode == 409 &&
            (e.message.contains('transactions.dedup_hash') ||
                e.message.contains('dedup'));
        if (!isDedupConflict) rethrow;
        // 同一去重键已有账目：视为已入账，继续移除本机待核对项（不重复记一笔）。
      }
      if (!sameScope()) return;
      // 先持久化「待原生移除」，再从本机列表/缓存摘除：此后 ack 失败或重启都只重试 ack。
      await markPendingReviewAck(id, txnId: dedupKey);
      _removeLocalPaymentReview(id);
      await _savePaymentReviewCacheScoped(paymentReviews);
      notifyListeners();
      await _ackAfterHandled(id);
      if (sameScope()) await _refreshPendingReviewReminderAfterChange();
    } finally {
      _paymentReviewSubmitLocks.remove(id);
    }
  }

  /// 忽略一条本机待核对通知：ack 原生队列 + 从列表与缓存移除（不生成任何账目）。
  /// v2.3 B3：先持久化「待原生移除」再移出列表/缓存；ack 失败仅保留待移除记录，下次同步只重试 ack。
  Future<void> dismissPaymentReview(String reviewId) async {
    final id = reviewId.trim();
    if (id.isEmpty) return;
    if (!_paymentReviewSubmitLocks.add(id)) return;
    final gen = _sessionGen;
    final memberAtStart = currentMember?['id']?.toString() ?? '';
    bool sameScope() =>
        gen == _sessionGen &&
        memberAtStart == (currentMember?['id']?.toString() ?? '');
    try {
      await markPendingReviewAck(id);
      _removeLocalPaymentReview(id);
      await _savePaymentReviewCacheScoped(paymentReviews);
      notifyListeners();
      if (!sameScope()) return;
      await _ackAfterHandled(id);
      if (sameScope()) await _refreshPendingReviewReminderAfterChange();
    } finally {
      _paymentReviewSubmitLocks.remove(id);
    }
  }

  /// 调用服务端 LLM 兜底识别一条本机待核对通知（POST /api/payment-events/parse-text）：
  /// 只返回建议字段与置信度，绝不自动入账；失败/未配置等抛出 [PaymentInboxApiException]。
  Future<PaymentAiParseResult> aiParsePaymentReview(
    Map<String, dynamic> review,
  ) => paymentReviewApi.aiParseReview(review);

  // ===== v2.0：误识别拉黑 / 核对即学习 =====

  /// 加载本地拉黑关键词（SharedPreferences；失败保留当前值）。
  Future<void> loadBlockedPaymentKeywords() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      blockedPaymentKeywords =
          prefs.getStringList(_kBlockedPaymentKeywords) ?? <String>[];
    } catch (_) {
      // ignore
    }
  }

  /// 保存本地拉黑关键词（去空、去重、最多 200 条），并通知界面。
  Future<void> saveBlockedPaymentKeywords(List<String> keywords) async {
    final next = <String>[];
    for (final raw in keywords) {
      final k = raw.trim();
      if (k.length < 2 || next.contains(k)) continue;
      next.add(k.length > 40 ? k.substring(0, 40) : k);
      if (next.length >= 200) break;
    }
    blockedPaymentKeywords = next;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_kBlockedPaymentKeywords, next);
    } catch (_) {
      // ignore
    }
    notifyListeners();
  }

  /// 追加拉黑关键词（合并去重后持久化）。
  Future<void> blockPaymentKeywords(Iterable<String> keywords) async {
    final merged = <String>[...blockedPaymentKeywords];
    for (final k in keywords) {
      final t = k.trim();
      if (t.length >= 2 && !merged.contains(t)) merged.add(t);
    }
    if (merged.length == blockedPaymentKeywords.length) return;
    await saveBlockedPaymentKeywords(merged);
  }

  /// 待导入通知是否命中拉黑关键词（counterparty/merchant/note/title 任一命中）。
  bool isPaymentBlocked({
    String? counterparty,
    String? merchant,
    String? note,
    String? title,
  }) {
    if (blockedPaymentKeywords.isEmpty) return false;
    for (final t in [counterparty, merchant, note, title]) {
      if (matchesBlockedPaymentKeyword(t, blockedPaymentKeywords)) return true;
    }
    return false;
  }

  /// 「这不是账单」：软删 pending 交易 + 把对方/备注关键词加入本地拉黑集合。
  Future<void> rejectTransactionAsBill(Map<String, dynamic> tx) async {
    final id = tx['id']?.toString() ?? '';
    if (id.isEmpty) return;
    await blockPaymentKeywords(paymentBlockKeywordsFor(tx));
    await deleteItem('transactions', id);
  }

  /// 「这不是账单」（本机待核对通知）：拉黑来源关键词 + ack 并移除本机待核对条目。
  Future<void> rejectPaymentReviewAsBill(
    String reviewId, {
    Map<String, dynamic>? review,
  }) async {
    final id = reviewId.trim();
    if (id.isEmpty) return;
    Map<String, dynamic>? row = review;
    if (row == null) {
      for (final r in paymentReviews) {
        if (paymentReviewIdOf(r) == id) {
          row = r;
          break;
        }
      }
    }
    if (row != null) {
      final keys = paymentBlockKeywordsFor({
        'counterparty': row['counterparty'],
        'merchant': row['merchant'],
        'note': row['raw_summary'] ?? row['summary'],
        'title': row['title'],
      });
      await blockPaymentKeywords(keys);
    }
    await dismissPaymentReview(id);
  }

  /// v2.0 核对即学习：改分类时调用 POST /api/txn-rules/learn 沉淀一条规则。
  /// 失败不阻塞（离线/超限/未配置返回 false）。
  Future<bool> learnTxnRule({
    String? txnId,
    String? counterparty,
    String? merchant,
    String? note,
    required String category,
  }) async {
    final cat = category.trim();
    if (cat.isEmpty || !isConfigured) return false;
    try {
      await txnRulesApi.learn(
        txnId: txnId,
        counterparty: counterparty,
        merchant: merchant,
        note: note,
        category: cat,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int> syncPendingPaymentNotifications() async {
    // v2.5.9：打开/回到前台时先主动补扫通知栏里现存未划掉的支付通知，再拉取队列。
    await NativeBridge.scanActivePaymentNotifications();
    // v1.9：本机待核对通知独立于服务器配置，先同步（离线也可见）。
    await syncPendingPaymentReviews();
    if (!isConfigured) return 0;
    final items = await NativeBridge.drainPendingPayments();
    // 当前活跃成员 id 的现有字段是 currentMember['id']（AppState 没有单独的 activeMemberId 字段）。
    final activeMemberId = currentMember?['id']?.toString() ?? '';
    int imported = 0;
    int failed = 0;

    // 金额优先取原生结构化字段 amount_cents（整数分）；缺失/非数值时才回退旧字段 amount（元）。
    int? amountCentsOf(Map<String, dynamic> item) {
      final rawCents = item['amount_cents'];
      if (rawCents is num && rawCents.isFinite) return rawCents.round();
      final rawAmount = item['amount'];
      if (rawAmount is num && rawAmount.isFinite) {
        return (rawAmount * 100).round();
      }
      return null;
    }

    String noteOf(Map<String, dynamic> item, {required bool isRefund}) {
      final baseNote = item['note']?.toString().trim() ?? '';
      if (!isRefund) return baseNote;
      final merchant = item['merchant']?.toString().trim() ?? '';
      // 退款本轮映射成 income + 分类「退款」，把原备注与商户信息一起带上，
      // note 前缀「退款待核对」提示用户确认（confirm_status 仍为 pending）。
      return <String>[
        '退款待核对',
        if (baseNote.isNotEmpty) baseNote,
        if (merchant.isNotEmpty && !baseNote.contains(merchant)) merchant,
      ].join(' · ');
    }

    for (final item in items) {
      final rawHash = item['dedup_hash']?.toString() ?? '';
      // 没有 dedup_hash 无法去重也无法 ack，只能留在队列并计失败。
      if (rawHash.isEmpty) {
        failed++;
        continue;
      }
      final needsReview =
          item['needs_review'] == true || item['needs_review'] == 'true';
      final cents = amountCentsOf(item);
      final rawType = item['type']?.toString() ?? '';
      final typeOk =
          rawType == 'expense' || rawType == 'income' || rawType == 'refund';
      // 防御性跳过不可导入项：needs_review、金额缺失/<=0、未知方向都绝不入账。
      // 原生端已把歧义项放进物理隔离的 review_queue_json（不会出现在 queue_json），
      // 正常数据不会走到这里；若历史/异常数据出现，直接 ack 从 queue_json 移除，
      // 避免它每次同步都被重新读出成为毒丸、阻塞后续通知入账。
      // ackPayment 只删除 queue_json 中的原始 hash 项，不会动 review_queue_json。
      if (needsReview || cents == null || cents <= 0 || !typeOk) {
        await NativeBridge.ackPayment(rawHash);
        continue;
      }
      final isRefund = rawType == 'refund';
      // v2.0：命中本地拉黑关键词（「这不是账单」）→ 直接 ack，不入账
      final cpRaw = item['counterparty']?.toString().trim() ?? '';
      final merchantRaw = item['merchant']?.toString().trim() ?? '';
      final itemCounterparty = cpRaw.isNotEmpty ? cpRaw : merchantRaw;
      final itemNote = item['note']?.toString().trim() ?? '';
      if (isPaymentBlocked(
        counterparty: itemCounterparty,
        merchant: merchantRaw,
        note: itemNote,
      )) {
        await NativeBridge.ackPayment(rawHash);
        continue;
      }
      final itemKindRaw = (item['kind']?.toString().trim() ?? '');
      final itemKind = itemKindRaw.isEmpty ? 'payment' : itemKindRaw;
      final rawConfidence = item['category_confidence'];
      final categoryConfidence = rawConfidence is num
          ? rawConfidence.toDouble()
          : (double.tryParse(rawConfidence?.toString() ?? '') ?? 0.0);
      // 默认开启自动确认；允许 memberSettings.auto_confirm_payments == false 关闭
      final enableAutoConfirm = autoConfirmPayments;
      // 非首次商户：当前成员已有同名 counterparty（或 merchant）的 confirmed 交易
      var isFirstMerchant = true;
      if (itemCounterparty.isNotEmpty) {
        final cpKey = itemCounterparty.toLowerCase();
        isFirstMerchant = !transactions.any((tx) {
          if (tx['confirm_status'] != 'confirmed') return false;
          final deleted = tx['deleted_at']?.toString().trim() ?? '';
          if (deleted.isNotEmpty && deleted != 'null') return false;
          final owner = tx['owner_id']?.toString() ?? '';
          if (activeMemberId.isNotEmpty &&
              owner.isNotEmpty &&
              owner != activeMemberId) {
            return false;
          }
          final a = tx['counterparty']?.toString().trim().toLowerCase() ?? '';
          final b = tx['merchant']?.toString().trim().toLowerCase() ?? '';
          return a == cpKey || b == cpKey;
        });
      }
      final autoConfirm =
          !isRefund &&
          shouldAutoConfirmAutoPayment(
            amountCents: cents,
            categoryConfidence: categoryConfidence,
            isFirstMerchant: isFirstMerchant,
            enableAutoConfirm: enableAutoConfirm,
            kind: itemKind,
            isRefund: isRefund,
          );
      final itemCategory = item['category']?.toString() ?? '';
      final itemRelatedTxnNo = item['related_txn_no']?.toString().trim() ?? '';
      // 服务端 transactions.type 目前只允许 expense/income：refund 映射为 income + 分类「退款」，
      // 金额按正数计入收入；note 写「退款待核对 · 原备注 · 商户」，等待人工确认。
      final payload = <String, dynamic>{
        'id': _uuid.v4(),
        // 以整数分换算回元，避免 0.1+0.2 之类的浮点累计误差参与金额比较。
        'amount': cents / 100,
        'type': isRefund ? 'income' : rawType,
        // v2.0：低置信度时解析器输出空分类，保留空串让服务端用户规则/历史补全
        'category': isRefund ? '退款' : itemCategory,
        // v2.0：分类来源与结构化字段（规则链路依赖 kind/counterparty/category_source）
        'category_source': 'parser',
        'kind': itemKind,
        if (itemCounterparty.isNotEmpty) 'counterparty': itemCounterparty,
        if (itemRelatedTxnNo.isNotEmpty) 'related_txn_no': itemRelatedTxnNo,
        'note': noteOf(item, isRefund: isRefund),
        'source': 'auto_notification',
        // 服务端 ux_transactions_dedup 是全局唯一索引：写入时带上活跃成员前缀做作用域隔离，
        // 不同成员收到同一笔通知（原生 hash 相同）不会互相误判为重复。
        // ackPayment 仍传原生队列键（未加前缀的 rawHash）。
        'dedup_hash': '$activeMemberId|$rawHash',
        'confirm_status': autoConfirm ? 'confirmed' : 'pending',
        'occurred_at': item['occurred_at'],
      };
      try {
        await client.upsertResource('transactions', payload);
        imported += 1;
        final occ =
            DateTime.tryParse(item['occurred_at']?.toString() ?? '') ??
            DateTime.now();
        unawaited(CaptureHealthService().recordCaptureEvent(occ));
      } catch (e) {
        if (e is! ApiException ||
            e.statusCode != 409 ||
            !e.message.contains('transactions.dedup_hash')) {
          failed++;
          continue;
        }
      }
      await NativeBridge.ackPayment(rawHash);
    }
    if (imported > 0) await syncAll();
    if (paymentReviews.isNotEmpty) notifyListeners();
    if (failed > 0) {
      lastError = '已导入 $imported 笔，$failed 笔仍在本机，联网后请重新导入';
      notifyListeners();
      return -1;
    }
    return imported;
  }

  Future<Map<String, dynamic>> runRulesAndSync() async {
    final res = await client.runRules();
    await syncAll();
    return res;
  }

  Future<void> generateWeeklyReport() async {
    if (!isConfigured || isGeneratingReport) return;
    isGeneratingReport = true;
    notifyListeners();
    try {
      await client.generateWeeklyReport();
      await syncAll();
    } finally {
      isGeneratingReport = false;
      notifyListeners();
    }
  }

  // --- 家庭聊天（v1.7 C1–C3）---

  /// 排序规则（契约 4.1）：服务端确认的消息按 created_at 升序、同时间按 id 升序；
  /// 本机未确认的消息（队列中 pending/uploading/unknown/failed）稳定排在时间线末尾，
  /// 按本地发送顺序；置顶只影响派生摘要，不参与排序。
  void _sortMessagesForDisplay() {
    final order = <String, int>{};
    final q = _chatQueue;
    if (q != null) {
      for (var i = 0; i < q.entries.length; i++) {
        order[q.entries[i].id] = i;
      }
    }
    int ts(Map<String, dynamic> m) =>
        parseServerTime(m['created_at'])?.millisecondsSinceEpoch ?? 0;
    String idOf(Map<String, dynamic> m) => m['id']?.toString() ?? '';
    bool isLocal(Map<String, dynamic> m) =>
        m['_local_pending'] == true || order.containsKey(idOf(m));
    int localRank(Map<String, dynamic> m) {
      final id = idOf(m);
      final qIdx = order[id];
      if (qIdx != null) return qIdx;
      final lIdx = _localSendOrder.indexOf(id);
      if (lIdx >= 0) return 1000000 + lIdx;
      return 2000000 + ts(m);
    }

    messages.sort((a, b) {
      final al = isLocal(a);
      final bl = isLocal(b);
      if (al != bl) return al ? 1 : -1;
      if (al && bl) {
        final c = localRank(a).compareTo(localRank(b));
        if (c != 0) return c;
      }
      final t = ts(a).compareTo(ts(b));
      if (t != 0) return t;
      return idOf(a).compareTo(idOf(b));
    });
  }

  /// 置顶摘要（派生视图，不参与时间线排序）。
  List<Map<String, dynamic>> get pinnedMessages => messages
      .where((m) => m['is_pinned'] == 1 && m['_local_pending'] != true)
      .toList();

  /// 家庭首页摘要用的最后一条普通时间线消息（置顶不会插到最上面）。
  Map<String, dynamic>? get latestFamilyMessage {
    for (var i = messages.length - 1; i >= 0; i--) {
      final m = messages[i];
      if (m['_local_pending'] == true) continue;
      return m;
    }
    return null;
  }

  Map<String, dynamic>? _rowById(String id) {
    for (final m in messages) {
      if (m['id']?.toString() == id) return m;
    }
    return null;
  }

  // ===== v1.9 C4 家庭聊天联动（纯增量：只新增字段/方法，不改既有签名与行为） =====

  /// SSE `family_message` 触发的轻量刷新：只刷新 messages 单资源（不改既有的
  /// [refreshMessages] 行为）；失败只置 messagesRefreshFailed，不抛出。
  Future<void> refreshMessagesFromEvent() => _refreshMessages();

  /// SSE `reconcile_update` 触发的轻量刷新结果（最近一次），以及版本号/时间。
  Map<String, dynamic>? lastReconcileSnapshot;
  DateTime? lastReconcileSnapshotAt;

  /// 最近一次对账快照所属成员；切人/换分区后旧快照作废。
  String _reconcileSnapshotMemberId = '';
  /// 最近一次对账快照所属会话代次；会话切换后旧快照不再视为当前成员的有效缓存。
  int _reconcileSnapshotSessionGen = -1;
  int reconcileSnapshotVersion = 0;

  /// 待核对页可订阅的回调（页面可不必轮询；不订阅也不影响其它逻辑）。
  final List<void Function(Map<String, dynamic> snapshot)>
  reconcileUpdateListeners = <void Function(Map<String, dynamic> snapshot)>[];

  /// SSE `reconcile_update` 触发的轻量刷新：拉取 `/api/reconcile/today`，更新本地
  /// 快照并通知订阅者；失败静默（debugPrint），不抛出、不清空旧快照。
  Future<void> refreshReconcileLight() async {
    if (!isConfigured) return;
    final genAtStart = _sessionGen;
    final memberAtStart = currentMember?['id']?.toString() ?? '';
    try {
      final snapshot = await LifeOsApiClient(
        baseUrl: serverUrl,
        apiKey: apiKey,
      ).getReconcileToday();
      // 迟到响应：会话已切换或成员已变化时直接丢弃，不覆盖新人的快照。
      if (genAtStart != _sessionGen ||
          memberAtStart != (currentMember?['id']?.toString() ?? '')) {
        return;
      }
      lastReconcileSnapshot = snapshot;
      lastReconcileSnapshotAt = DateTime.now();
      _reconcileSnapshotMemberId = memberAtStart;
      _reconcileSnapshotSessionGen = genAtStart;
      reconcileSnapshotVersion++;
      for (final listener in List<void Function(Map<String, dynamic>)>.of(
        reconcileUpdateListeners,
      )) {
        try {
          listener(snapshot);
        } catch (e) {
          debugPrint('reconcile listener failed: $e');
        }
      }
      notifyListeners();
    } catch (e) {
      debugPrint('reconcile light refresh failed: $e');
    }
  }

  /// 未读摘要「待办 → 建待办」的幂等记录：action item 索引 → 已创建的待办 ID。
  final Map<int, String> _chatSummaryTodoIds = <int, String>{};

  /// 把未读摘要里第 [index] 条 `action_items` 建成待办（与既有 [addTodo] 同样的
  /// 乐观行结构：`source_type=manual`、`is_completed=0`）；重复调用返回同一 ID，
  /// 不重复创建。返回新建（或已存在）的待办 ID。
  Future<String> createTodoFromChatSummary(
    int index,
    ChatActionItem item,
  ) async {
    final existing = _chatSummaryTodoIds[index];
    if (existing != null) return existing;
    final title = item.title.trim();
    if (title.isEmpty) {
      throw ArgumentError('待办内容不能为空');
    }
    final due = _normalizeChatSummaryDue(item.dueDate);
    final id = _uuid.v4();
    final row = <String, dynamic>{
      'id': id,
      'title': title,
      'source_type': 'manual',
      'is_top_focus': 0,
      'due_date': ?due,
      'is_completed': 0,
    };
    await _optimisticUpsert('todos', row);
    _chatSummaryTodoIds[index] = id;
    return id;
  }

  /// 摘要里的 due_date 可能是 `YYYY-MM-DD`、ISO 时间或口语描述；只保留可解析的
  /// 日期部分（`YYYY-MM-DD`），解析不了就不带截止日期，不让建待办失败。
  static String? _normalizeChatSummaryDue(String? raw) {
    final s = raw?.trim() ?? '';
    if (s.isEmpty) return null;
    final m = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(s);
    if (m == null) return null;
    final y = m.group(1)!;
    final mo = m.group(2)!.padLeft(2, '0');
    final d = m.group(3)!.padLeft(2, '0');
    final month = int.parse(mo);
    final day = int.parse(d);
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    return '$y-$mo-$d';
  }

  String _chatMemberId() {
    final id = currentMember?['id']?.toString();
    if (id != null && id.isNotEmpty) return id;
    // 离线首启：已从上次确认身份恢复成员 ID 时，按该成员定位自己的待发队列（不猜同名成员）。
    if (_accountMemberId.isNotEmpty) return _accountMemberId;
    return 'anonymous';
  }

  String get chatInstanceId => FamilyChatQueue.normalizeInstance(serverUrl);

  /// 仅用于本地展示和分区筛选，不能据此授予任何权限。
  String? get displayMemberId {
    final id = currentMember?['id']?.toString().trim() ?? '';
    if (id.isNotEmpty) return id;
    return isConfigured &&
            accountScopeKey.isNotEmpty &&
            _accountMemberId.isNotEmpty
        ? _accountMemberId
        : null;
  }

  String get chatMemberId => _chatMemberId();

  String _currentChatScopeKey() => FamilyChatQueue.storageKeyFor(
    FamilyChatQueue.normalizeInstance(serverUrl),
    _chatMemberId(),
  );

  FamilyChatQueue? get _currentChatQueue {
    final q = _chatQueue;
    if (q == null) return null;
    return q.scopeKey == _currentChatScopeKey() ? q : null;
  }

  Future<String> loadChatDraft() => FamilyChatQueue.loadDraft(
    instanceId: chatInstanceId,
    memberId: chatMemberId,
  );

  Future<void> saveChatDraft(String text) => FamilyChatQueue.saveDraft(
    instanceId: chatInstanceId,
    memberId: chatMemberId,
    text: text,
  );

  Future<void> clearChatDraft() => FamilyChatQueue.clearDraft(
    instanceId: chatInstanceId,
    memberId: chatMemberId,
  );

  /// 取得当前 实例+成员 的待发队列；账号/实例切换时重新加载并切换视图。
  Future<FamilyChatQueue> _ensureChatQueue() async {
    final instanceId = FamilyChatQueue.normalizeInstance(serverUrl);
    final memberId = _chatMemberId();
    final key = FamilyChatQueue.storageKeyFor(instanceId, memberId);
    final existing = _chatQueue;
    if (existing != null && existing.scopeKey == key) return existing;
    final loading = _chatQueueLoading;
    if (loading != null) {
      try {
        await loading;
      } catch (_) {}
      return _ensureChatQueue();
    }
    final completer = Completer<FamilyChatQueue>();
    _chatQueueLoading = completer.future;
    final gen = _sessionGen;
    try {
      final hadScope = _chatQueueScope.isNotEmpty && _chatQueueScope != key;
      _chatQueueScope = key;
      final q = await FamilyChatQueue.load(instanceId, memberId);
      if (gen != _sessionGen) {
        // 账号/分区已切换：不把旧账号的队列合并进当前账号的消息列表。
        completer.complete(q);
        return q;
      }
      _chatQueue = q;
      if (hadScope) {
        messages = [];
        _localSendOrder.clear();
        _chatInFlight.clear();
        _chatCancelled.clear();
        _pinsInFlight.clear();
        _chatSendFutures.clear();
      }
      final changed = _syncLocalRowsFromQueue(q);
      _sortMessagesForDisplay();
      if (changed || hadScope) notifyListeners();
      completer.complete(q);
      return q;
    } catch (e, st) {
      completer.completeError(e, st);
      rethrow;
    } finally {
      _chatQueueLoading = null;
    }
  }

  Map<String, dynamic> _localRowFromEntry(FamilyChatPending e) {
    return <String, dynamic>{
      'id': e.id,
      'content': e.content,
      // null 也要写：换图/重置上传后要覆盖旧行里残留的远端地址。
      'image_url': e.imageUrl,
      if (e.localMediaPath != null) '_local_media_path': e.localMediaPath,
      if (e.attachmentId != null) '_local_attachment_id': e.attachmentId,
      if (e.mediaMime != null) '_local_media_mime': e.mediaMime,
      if (e.mediaWidth != null) '_local_media_width': e.mediaWidth,
      if (e.mediaHeight != null) '_local_media_height': e.mediaHeight,
      if (e.remoteFilename != null) '_local_remote_filename': e.remoteFilename,
      '_local_upload_attempt': e.uploadAttempt,
      if (e.replyToId != null && e.replyToId!.isNotEmpty)
        'reply_to_id': e.replyToId,
      if (e.mentions.isNotEmpty) 'mentions': e.mentions,
      'is_pinned': e.pinned ? 1 : 0,
      'owner_id': e.memberId,
      'author_name': currentMember?['name']?.toString() ?? '我',
      'created_at': e.createdAtLocal,
      'updated_at': e.createdAtLocal,
      '_local_pending': true,
      '_local_status': e.status,
      '_local_attempt': e.attempt,
      // null 也写：重试/换图清除错误后要覆盖旧行里残留的 _local_error。
      '_local_error': e.lastError,
    };
  }

  /// 让内存中的本机未确认行与持久队列保持一致（队列是唯一真相）。
  bool _syncLocalRowsFromQueue(FamilyChatQueue q) {
    String sig() => messages
        .map(
          (m) =>
              '${m['id']}|${m['_local_pending']}|${m['_local_status']}|${m['image_url']}|${m['_local_media_path']}|${m['_local_error']}',
        )
        .join(',');
    final before = sig();
    final byId = {for (final e in q.entries) e.id: e};
    final next = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final m in messages) {
      final id = m['id']?.toString() ?? '';
      if (!seen.add(id)) continue;
      if (m['_local_pending'] == true || byId.containsKey(id)) {
        final e = byId[id];
        if (e == null) continue;
        next.add({...m, ..._localRowFromEntry(e)});
      } else {
        next.add(m);
      }
    }
    for (final e in q.entries) {
      if (!seen.add(e.id)) continue;
      next.add(_localRowFromEntry(e));
    }
    messages = next;
    return before != sig();
  }

  bool _serverRowMatchesEntry(
    Map<String, dynamic> row,
    FamilyChatPending entry,
  ) {
    final content = row['content']?.toString();
    if (content != null && content.isNotEmpty && content != entry.content) {
      return false;
    }
    final owner = row['owner_id']?.toString();
    if (owner != null && owner.isNotEmpty && owner != entry.memberId) {
      return false;
    }
    return true;
  }

  Map<String, dynamic>? _findRow(List<Map<String, dynamic>> rows, String id) {
    for (final r in rows) {
      if (r['id']?.toString() == id) return r;
    }
    return null;
  }

  bool _isDefiniteSendRejection(Object e) {
    if (e is ApiException) {
      final code = e.statusCode;
      return code >= 400 && code < 500 && code != 408 && code != 429;
    }
    return false;
  }

  String _chatErrorText(Object e) =>
      e is ApiException ? e.message : e.toString();

  /// 服务端同步/刷新得到的 messages 行：与本地队列按 ID 合并。
  /// 服务端已有的 ID（即使还没有 seq）视为已发送；本地未确认的保留在末尾。
  Future<void> _applyServerMessageRows(List<Map<String, dynamic>> rows) async {
    final q = _currentChatQueue;
    final serverIds = <String>{};
    for (final r in rows) {
      final id = r['id']?.toString();
      if (id != null) serverIds.add(id);
    }
    if (q != null) {
      for (final e in q.entries.toList()) {
        if (serverIds.contains(e.id)) {
          await q.remove(e.id);
          _localSendOrder.remove(e.id);
        }
      }
    }
    final pending = <Map<String, dynamic>>[];
    for (final m in messages) {
      final id = m['id']?.toString() ?? '';
      if (serverIds.contains(id)) continue;
      if (m['_local_pending'] == true || (q?.byId(id) != null)) pending.add(m);
    }
    final next = <Map<String, dynamic>>[];
    final seen = <String>{};
    for (final r in rows) {
      final id = r['id']?.toString() ?? '';
      if (!seen.add(id)) continue;
      final merged = Map<String, dynamic>.from(r);
      if (_pinsInFlight.contains(id)) {
        final prev = _rowById(id);
        if (prev != null) {
          merged['is_pinned'] = prev['is_pinned'];
          merged['pinned_by'] = prev['pinned_by'];
          merged['pinned_at'] = prev['pinned_at'];
        }
      }
      next.add(merged);
    }
    messages = [...next, ...pending];
    _sortMessagesForDisplay();
  }

  /// v1.7 C3：发送失败/结果不明的消息用原 ID 重试（不会新增第二行）。
  Future<void> retryFamilyMessage(String id) async {
    final q = await _ensureChatQueue();
    final entry = q.byId(id);
    if (entry == null) return;
    await _startChatSend(id);
  }

  /// 网络恢复后把本机未确认的队列项补发出去（由 App 回到前台 / 聊天页刷新成功后调用）。
  ///
  /// v1.9 O3：除 `pending` 外，之前因断网/超时停在 `unknown` 或可重试 `failed`
  /// （非明确 4xx 拒绝、非本机图片丢失）的项也会用同一消息 ID 自动补发；
  /// 发送成功后由 `_markChatSent` 移除队列项并用服务端行替换本地 pending 行。
  Future<void> flushPendingChatMessages() async {
    if (!isConfigured) return;
    FamilyChatQueue q;
    try {
      q = await _ensureChatQueue();
    } catch (_) {
      return;
    }
    for (final e in q.entries.toList()) {
      final retryableFailed =
          e.status == FamilyChatStatus.failed && !e.rejected;
      if (e.status == FamilyChatStatus.pending ||
          e.status == FamilyChatStatus.unknown ||
          retryableFailed) {
        unawaited(_startChatSend(e.id));
      }
    }
  }

  /// 删除本机未确认（待发/失败/结果不明/上传中）的消息行与队列记录。
  Future<void> deleteLocalFamilyMessage(String id) async {
    final q = await _ensureChatQueue();
    final e = q.byId(id);
    if (e == null) return;
    if (_chatInFlight.contains(id)) {
      _chatCancelled.add(id);
    }
    await q.remove(id);
    // 同时清理私有的本机图片引用（仅限本应用媒体目录内的文件）。
    await FamilyChatMediaStore.discard(e.localMediaPath);
    _localSendOrder.remove(id);
    messages.removeWhere(
      (m) => m['id']?.toString() == id && m['_local_pending'] == true,
    );
    _sortMessagesForDisplay();
    notifyListeners();
    await _saveCache(resources: const <String>{'messages'});
  }

  final Map<String, Future<void>> _chatSendFutures = <String, Future<void>>{};

  Future<void> _startChatSend(String id) {
    final existing = _chatSendFutures[id];
    if (existing != null) return existing;
    final op = OperationTraceStore.instance.begin('chat_send');
    late final Future<void> fut;
    fut = () async {
      try {
        await _dispatchChatEntry(id);
        op.finish(status: 'ok');
      } catch (e) {
        op.fail(errorCode: sanitizeSyncError(e));
        rethrow;
      } finally {
        if (identical(_chatSendFutures[id], fut)) _chatSendFutures.remove(id);
      }
    }();
    _chatSendFutures[id] = fut;
    return fut;
  }

  Future<void> _dispatchChatEntry(String id) async {
    final q = _currentChatQueue;
    final entry0 = q?.byId(id);
    if (q == null || entry0 == null) return;
    if (_chatInFlight.contains(id)) return;
    final api = LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);
    _chatInFlight.add(id);
    _chatCancelled.remove(id);
    try {
      var entry = entry0.copyWith(
        status: FamilyChatStatus.uploading,
        attempt: entry0.attempt + 1,
        clearLastError: true,
      );
      await q.put(entry);
      if (identical(_currentChatQueue, q)) {
        _syncLocalRowsFromQueue(q);
        _sortMessagesForDisplay();
        notifyListeners();
        await _saveCache();
      }
      // v1.7 C3 媒体：图片消息先上传附件。只有「有本机引用且还没有远端 URL」
      // 才上传；上传成功立即把 URL/文件名落盘进队列记录，之后的任何重试
      // （消息提交失败、结果不明、杀进程恢复）都直接跳过上传，只补消息提交。
      if (entry.needsMediaUpload) {
        final localPath = entry.localMediaPath!;
        List<int>? bytes;
        try {
          final f = File(localPath);
          if (await f.exists()) bytes = await f.readAsBytes();
        } catch (_) {
          bytes = null;
        }
        if (_chatCancelled.contains(id)) return;
        if (bytes == null || bytes.isEmpty) {
          await _markChatFailed(q, entry, '本地图片已丢失，请重新选图或删除', rejected: true);
          return;
        }
        Map<String, dynamic> uploaded;
        try {
          uploaded = await api.uploadImage(
            base64Encode(bytes),
            mime: entry.mediaMime ?? 'image/jpeg',
          );
        } catch (e) {
          if (_chatCancelled.contains(id)) return;
          if (_isDefiniteSendRejection(e)) {
            await _markChatFailed(
              q,
              entry,
              '图片上传失败：${_chatErrorText(e)}',
              rejected: true,
            );
            return;
          }
          // 上传超时/断网/5xx：附件还没有可落盘的 URL。服务端上传接口按随机
          // 文件名落库、不支持按附件 ID 回查，只能先按消息 ID 核对（上次可能
          // 已提交成功），仍没有则标为失败交给用户重试：同一消息 ID、同一
          // 本机附件重传，成功后仍以同一消息 ID 提交，不会出现第二条消息。
          entry = entry.copyWith(
            status: FamilyChatStatus.unknown,
            lastError: _chatErrorText(e),
          );
          await q.put(entry);
          if (identical(_currentChatQueue, q)) {
            _syncLocalRowsFromQueue(q);
            _sortMessagesForDisplay();
            notifyListeners();
            await _saveCache();
          }
          try {
            final rows = await api.listResource('messages');
            final found = _findRow(rows, id);
            if (found != null && _serverRowMatchesEntry(found, entry)) {
              await _markChatSent(q, entry, found);
              return;
            }
          } catch (_) {}
          if (_chatCancelled.contains(id)) return;
          await _markChatFailed(q, entry, '图片上传结果不明，可重试（同一附件重传，不会重复发出消息）');
          return;
        }
        if (_chatCancelled.contains(id)) return;
        final rawUrl = uploaded['url']?.toString();
        if (rawUrl == null || rawUrl.isEmpty) {
          await _markChatFailed(q, entry, '图片上传失败：服务端未返回图片地址', rejected: true);
          return;
        }
        entry = entry.copyWith(
          imageUrl: rawUrl,
          remoteFilename: uploaded['filename']?.toString(),
          uploadAttempt: entry.uploadAttempt + 1,
        );
        await q.put(entry);
        if (identical(_currentChatQueue, q)) {
          _syncLocalRowsFromQueue(q);
          _sortMessagesForDisplay();
          notifyListeners();
          await _saveCache();
        }
        if (_chatCancelled.contains(id)) return;
      }
      final payload = <String, dynamic>{
        'id': entry.id,
        'content': entry.content,
        'is_pinned': entry.pinned ? 1 : 0,
        if (entry.imageUrl != null) 'image_url': entry.imageUrl,
        // v1.9 C4：引用回复原消息 ID 与 @提及 的成员 ID 列表（服务端 sync 接受
        // `reply_to_id` 与 `mentions` 数组；`mentions_json` 由服务端列名派生）。
        if (entry.replyToId != null && entry.replyToId!.isNotEmpty)
          'reply_to_id': entry.replyToId,
        if (entry.mentions.isNotEmpty) 'mentions': entry.mentions,
      };
      Map<String, dynamic> res;
      try {
        res = await api.upsertResource('messages', payload);
      } catch (e) {
        if (_chatCancelled.contains(id)) return;
        if (_isDefiniteSendRejection(e)) {
          await _markChatFailed(q, entry, _chatErrorText(e), rejected: true);
          return;
        }
        // 超时/断网/5xx：结果不明，先按 ID 与服务器核对，再决定合并或失败。
        entry = entry.copyWith(
          status: FamilyChatStatus.unknown,
          lastError: _chatErrorText(e),
        );
        await q.put(entry);
        if (identical(_currentChatQueue, q)) {
          _syncLocalRowsFromQueue(q);
          _sortMessagesForDisplay();
          notifyListeners();
          await _saveCache();
        }
        try {
          final rows = await api.listResource('messages');
          final found = _findRow(rows, id);
          if (found != null && _serverRowMatchesEntry(found, entry)) {
            await _markChatSent(q, entry, found);
          } else {
            await _markChatFailed(q, entry, '未确认发送成功，可点重试再发一次');
          }
        } catch (verifyError) {
          if (_chatCancelled.contains(id)) return;
          final current = q.byId(id);
          if (current == null) return;
          entry = current.copyWith(lastError: _chatErrorText(verifyError));
          await q.put(entry);
          if (identical(_currentChatQueue, q)) {
            _syncLocalRowsFromQueue(q);
            _sortMessagesForDisplay();
            notifyListeners();
            await _saveCache();
          }
        }
        return;
      }
      if (_chatCancelled.contains(id)) return;
      final rawRow = res['row'] ?? res['message'];
      final serverRow = rawRow is Map
          ? rawRow.map((k, v) => MapEntry(k.toString(), v))
          : <String, dynamic>{
              if (res['id'] != null) 'id': res['id'],
              if (res['created_at'] != null) 'created_at': res['created_at'],
              if (res['updated_at'] != null) 'updated_at': res['updated_at'],
            };
      if (serverRow['id'] == null) serverRow['id'] = id;
      await _markChatSent(q, entry, serverRow);
    } finally {
      _chatInFlight.remove(id);
      _chatCancelled.remove(id);
    }
  }

  Future<void> _markChatSent(
    FamilyChatQueue q,
    FamilyChatPending entry,
    Map<String, dynamic> serverRow,
  ) async {
    if (_chatCancelled.contains(entry.id)) return;
    await q.remove(entry.id);
    _localSendOrder.remove(entry.id);
    final viewing = identical(_currentChatQueue, q);
    if (viewing) {
      final idx = messages.indexWhere((m) => m['id']?.toString() == entry.id);
      final merged = <String, dynamic>{
        if (idx >= 0) ...messages[idx],
        ...serverRow,
        'id': entry.id,
      };
      merged.removeWhere((k, _) => k.toString().startsWith('_local_'));
      if (merged['content'] == null) merged['content'] = entry.content;
      if (merged['created_at'] == null) {
        merged['created_at'] = entry.createdAtLocal;
      }
      if (merged['owner_id'] == null) merged['owner_id'] = entry.memberId;
      if (merged['is_pinned'] == null) {
        merged['is_pinned'] = entry.pinned ? 1 : 0;
      }
      if (merged['image_url'] == null && entry.imageUrl != null) {
        merged['image_url'] = entry.imageUrl;
      }
      if (idx >= 0) {
        messages[idx] = merged;
      } else {
        messages.add(merged);
      }
      _sortMessagesForDisplay();
      notifyListeners();
      await _saveCache(resources: const <String>{'messages'});
      // 后台只拉一次 messages，校准服务端真实 created_at / author_name。
      if (isConfigured) unawaited(_refreshMessages());
    }
  }

  Future<void> _markChatFailed(
    FamilyChatQueue q,
    FamilyChatPending entry,
    String message, {
    bool rejected = false,
  }) async {
    if (_chatCancelled.contains(entry.id)) return;
    final current = q.byId(entry.id);
    if (current == null) return;
    final failed = current.copyWith(
      status: FamilyChatStatus.failed,
      lastError: message,
      rejected: rejected,
    );
    await q.put(failed);
    if (identical(_currentChatQueue, q)) {
      _syncLocalRowsFromQueue(q);
      _sortMessagesForDisplay();
      notifyListeners();
      await _saveCache();
    }
  }

  Future<void> postFamilyMessage(
    String content, {
    String? imageUrl,
    bool pinned = false,
    String? localMediaPath,
    String? attachmentId,
    String? mediaMime,
    int? mediaWidth,
    int? mediaHeight,
    String? replyToId,
    List<String>? mentions,
  }) async {
    final clean = content.trim();
    final hasRemote = imageUrl != null && imageUrl.isNotEmpty;
    final hasLocal = localMediaPath != null && localMediaPath.isNotEmpty;
    final hasImage = hasRemote || hasLocal;
    if (clean.isEmpty && !hasImage) {
      throw ArgumentError('消息内容不能为空');
    }
    final q = await _ensureChatQueue();
    final id = _uuid.v4();
    final memberId = _chatMemberId();
    final instanceId = FamilyChatQueue.normalizeInstance(serverUrl);
    final stamp = DateTime.now().toUtc().toIso8601String();
    final entry = FamilyChatPending(
      id: id,
      content: clean.isEmpty ? '[图片]' : clean,
      imageUrl: hasRemote ? imageUrl : null,
      pinned: pinned,
      createdAtLocal: stamp,
      status: FamilyChatStatus.pending,
      memberId: memberId,
      instanceId: instanceId,
      localMediaPath: hasLocal ? localMediaPath : null,
      attachmentId: hasImage ? attachmentId : null,
      mediaMime: hasLocal
          ? (mediaMime ??
                FamilyChatMediaStore.normalizeMime(
                  null,
                  pathHint: localMediaPath,
                ))
          : null,
      mediaWidth: hasLocal ? mediaWidth : null,
      mediaHeight: hasLocal ? mediaHeight : null,
      replyToId: (replyToId == null || replyToId.trim().isEmpty)
          ? null
          : replyToId.trim(),
      mentions: List<String>.unmodifiable(<String>{
        for (final m in mentions ?? const <String>[])
          if (m.trim().isNotEmpty) m.trim(),
      }),
    );
    // 先落盘再发送：落盘失败直接抛出，不产生“以为发出了”的内存行。
    await q.put(entry);
    if (!identical(_currentChatQueue, q)) {
      await q.remove(id);
      throw StateError('账号已切换，消息未发送');
    }
    _localSendOrder.add(id);
    messages.add(_localRowFromEntry(entry));
    _sortMessagesForDisplay();
    notifyListeners();
    await _saveCache();
    await _startChatSend(id);
  }

  /// v1.7 C3 媒体：待发图片的本机文件丢失后，重新选图并暂存到私有目录，
  /// 把新附件写回同一条队列记录（同一消息 ID、重置远端 URL 等待重新上传）。
  /// 调用方随后调用 [retryFamilyMessage] 重发；不会新增第二条消息。
  Future<void> replaceLocalChatMedia(
    String id, {
    required String localMediaPath,
    required String attachmentId,
    String? mediaMime,
    int? mediaWidth,
    int? mediaHeight,
  }) async {
    final q = await _ensureChatQueue();
    final current = q.byId(id);
    if (current == null) return;
    final next = current.copyWith(
      localMediaPath: localMediaPath,
      attachmentId: attachmentId,
      mediaMime: mediaMime,
      mediaWidth: mediaWidth,
      mediaHeight: mediaHeight,
      clearImageUrl: true,
      status: FamilyChatStatus.pending,
      clearLastError: true,
    );
    await q.put(next);
    if (identical(_currentChatQueue, q)) {
      _syncLocalRowsFromQueue(q);
      _sortMessagesForDisplay();
      notifyListeners();
      await _saveCache();
    }
  }

  Future<void> togglePinMessage(Map<String, dynamic> msg) async {
    final id = msg['id']?.toString();
    if (id == null || id.isEmpty) return;
    final q = await _ensureChatQueue();
    final idx0 = messages.indexWhere((m) => m['id']?.toString() == id);
    if (idx0 < 0) return;
    final cur = messages[idx0];
    // 失败/结果不明/在途消息不可操作置顶。
    if (cur['_local_pending'] == true || q.byId(id) != null) {
      throw StateError('消息尚未发送成功，暂不能置顶');
    }
    final next = cur['is_pinned'] == 1 ? 0 : 1;
    final prevIsPinned = cur['is_pinned'];
    final prevPinnedBy = cur['pinned_by'];
    final prevPinnedAt = cur['pinned_at'];
    _pinsInFlight.add(id);
    // 只改置顶状态，不动顺序、不动作者/正文/时间。
    messages[idx0] = <String, dynamic>{
      ...cur,
      'is_pinned': next,
      'pinned_by': next == 1 ? _chatMemberId() : null,
      'pinned_at': next == 1 ? DateTime.now().toUtc().toIso8601String() : null,
    };
    notifyListeners();
    await _saveCache(resources: const <String>{'messages'});
    try {
      final api = LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);
      // 只发 {id, is_pinned}。
      final res = await api.upsertResource('messages', {
        'id': id,
        'is_pinned': next,
      });
      final raw = res['row'] ?? res['message'];
      final serverRow = raw is Map
          ? raw.map((k, v) => MapEntry(k.toString(), v))
          : const <String, dynamic>{};
      final i = messages.indexWhere((m) => m['id']?.toString() == id);
      if (i >= 0) {
        final m = Map<String, dynamic>.from(messages[i]);
        m['is_pinned'] = serverRow['is_pinned'] ?? next;
        if (serverRow.containsKey('pinned_by')) {
          m['pinned_by'] = serverRow['pinned_by'];
        }
        if (serverRow.containsKey('pinned_at')) {
          m['pinned_at'] = serverRow['pinned_at'];
        }
        messages[i] = m;
      }
    } catch (e) {
      final i = messages.indexWhere((m) => m['id']?.toString() == id);
      if (i >= 0) {
        messages[i] = <String, dynamic>{
          ...messages[i],
          'is_pinned': prevIsPinned,
          'pinned_by': prevPinnedBy,
          'pinned_at': prevPinnedAt,
        };
      }
      rethrow;
    } finally {
      _pinsInFlight.remove(id);
      notifyListeners();
      await _saveCache(resources: const <String>{'messages'});
    }
  }

  int _messagesRefreshSeq = 0;

  bool messagesRefreshFailed = false;
  String? messagesRefreshError;
  DateTime? lastMessagesSyncedAt;

  /// 已确认删除的消息墓碑（id → 带 deleted_at 的服务端行）；旧活跃回包不复活。
  Map<String, Map<String, dynamic>> _messageTombstones =
      <String, Map<String, dynamic>>{};

  /// messages 增量刷新单飞：在途刷新链（首轮 + 至多一次自动补拉）。
  Future<void>? _messagesRefreshFuture;

  /// 在途刷新期间到达的并发触发（并发刷新/SSE 事件）：本轮结束后补拉一次。
  bool _messagesRefreshAgain = false;

  /// v1.7：供聊天页前台轮询调用，只刷新 messages 单资源。
  Future<void> refreshMessages() => _refreshMessages();

  /// 只刷新 messages 单资源（不触发全量 syncAll、不置 isSyncing）。
  ///
  /// P0-D §6.1：`chatIncremental` 开启时走共享水位（`_syncCursor['messages']`）的
  /// 键集增量；关闭时保持旧版整表 `GET /api/messages` 行为不变。
  Future<void> _refreshMessages() {
    if (SyncToggles.instance.chatIncremental) {
      return _refreshMessagesIncremental();
    }
    return _legacyRefreshMessages();
  }

  /// 旧版整表刷新（kill switch 关闭 / 未启用增量时的原行为）。
  Future<void> _legacyRefreshMessages() async {
    if (!isConfigured) return;
    final gen = _sessionGen;
    final seq = ++_messagesRefreshSeq;
    final scopeKey = _currentChatScopeKey();
    final api = LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);
    try {
      final rows = await api.listResource('messages');
      if (gen != _sessionGen ||
          seq != _messagesRefreshSeq ||
          _currentChatScopeKey() != scopeKey) {
        return;
      }
      final q = await _ensureChatQueue();
      if (gen != _sessionGen ||
          seq != _messagesRefreshSeq ||
          _currentChatScopeKey() != scopeKey) {
        return;
      }
      final serverRows = <String, Map<String, dynamic>>{};
      for (final r in rows) {
        final id = r['id']?.toString();
        if (id != null) serverRows[id] = r;
      }
      for (final e in q.entries.toList()) {
        final found = serverRows[e.id];
        if (found != null && _serverRowMatchesEntry(found, e)) {
          await q.remove(e.id);
          _localSendOrder.remove(e.id);
        }
      }
      final next = <Map<String, dynamic>>[];
      final seen = <String>{};
      for (final r in rows) {
        final id = r['id']?.toString() ?? '';
        if (!seen.add(id)) continue;
        final merged = Map<String, dynamic>.from(r);
        if (_pinsInFlight.contains(id)) {
          final prev = _rowById(id);
          if (prev != null) {
            merged['is_pinned'] = prev['is_pinned'];
            merged['pinned_by'] = prev['pinned_by'];
            merged['pinned_at'] = prev['pinned_at'];
          }
        }
        next.add(merged);
      }
      // 本地未确认（队列中的 pending/uploading/unknown/failed）按发送顺序保留在末尾。
      for (final e in q.entries) {
        if (seen.contains(e.id)) continue;
        final prev = _rowById(e.id);
        final local = _localRowFromEntry(e);
        if (prev != null && prev['_local_pending'] == true) {
          next.add({...prev, ...local});
        } else {
          next.add(local);
        }
      }
      messages = next;
      _sortMessagesForDisplay();
      messagesRefreshFailed = false;
      messagesRefreshError = null;
      lastMessagesSyncedAt = DateTime.now();
      notifyListeners();
      await _saveCache();
    } catch (e) {
      if (gen != _sessionGen ||
          seq != _messagesRefreshSeq ||
          _currentChatScopeKey() != scopeKey) {
        return;
      }
      messagesRefreshFailed = true;
      messagesRefreshError = e.toString();
      debugPrint('刷新家庭留言失败：$e');
    }
  }

  // ===== v2.1 P0-D §6.1：家庭聊天增量拉取 / 合并 / 最小写入 =====

  static const int _kChatMaxPages = 60;

  /// 单飞入口：并发刷新/SSE 事件共用同一条刷新链；在途期间到达的触发只置位
  /// `_messagesRefreshAgain`，本轮结束后自动补拉一次（补拉期间到达的触发并入该次补拉）。
  Future<void> _refreshMessagesIncremental() {
    final active = _messagesRefreshFuture;
    if (active != null) {
      _messagesRefreshAgain = true;
      return active;
    }
    _messagesRefreshAgain = false;
    late final Future<void> fut;
    fut = _runMessagesRefreshChain().whenComplete(() {
      if (identical(_messagesRefreshFuture, fut)) {
        _messagesRefreshFuture = null;
      }
      _messagesRefreshAgain = false;
    });
    _messagesRefreshFuture = fut;
    return fut;
  }

  Future<void> _runMessagesRefreshChain() async {
    await _refreshMessagesIncrementalOnce();
    if (_messagesRefreshAgain) {
      _messagesRefreshAgain = false;
      await _refreshMessagesIncrementalOnce();
    }
    _messagesRefreshAgain = false;
  }

  bool _chatRefreshStale(int gen, int seq, String scopeKey) =>
      gen != _sessionGen ||
      seq != _messagesRefreshSeq ||
      _currentChatScopeKey() != scopeKey;

  /// 一次键集增量拉取：从 [afterSeq] 起缓冲全部页直到 `has_more=false`。
  /// 任一页失败/超时、游标未推进或超过页数上限时抛错（调用方保留旧列表与旧水位）；
  /// 回包发现会话/成员/刷新序号已变化（过期）时返回 null。
  Future<_ChatDeltaFetch?> _fetchMessagePages({
    required int afterSeq,
    required int gen,
    required int seq,
    required String scopeKey,
  }) async {
    final api = LifeOsApiClient(baseUrl: serverUrl, apiKey: apiKey);
    final rows = <Map<String, dynamic>>[];
    var legacy = false;
    int? maxSeq;
    String? cursor;
    var pages = 0;
    while (true) {
      pages++;
      if (pages > _kChatMaxPages) {
        throw StateError('messages 增量分页超过 $_kChatMaxPages 页');
      }
      final res = await api.listResourceAfter(
        'messages',
        afterSeq,
        limit: 500,
        cursor: cursor,
      );
      if (_chatRefreshStale(gen, seq, scopeKey)) return null;
      if (res['legacy'] == true) legacy = true;
      final rawItems = res['items'];
      final page = rawItems is List
          ? rawItems
                .whereType<Map>()
                .map((e) => Map<String, dynamic>.from(e))
                .toList()
          : <Map<String, dynamic>>[];
      rows.addAll(page);
      final pageMax = maxMessageChangeSeq(page);
      if (pageMax != null && (maxSeq == null || pageMax > maxSeq)) {
        maxSeq = pageMax;
      }
      if (legacy) break;
      if (res['has_more'] != true) break;
      final nextCursor = res['next_cursor']?.toString() ?? '';
      if (nextCursor.isEmpty || nextCursor == cursor) {
        throw StateError('messages 增量分页游标未推进');
      }
      cursor = nextCursor;
    }
    return _ChatDeltaFetch(rows: rows, legacy: legacy, maxSeq: maxSeq);
  }

  /// 刷新路径按表名 `family_messages` 记本地增量状态，同时镜像到同步资源名 `messages`。
  void _mirrorFamilyMessagesDeltaStatus() {
    final status = localDeltaStatus['family_messages'];
    if (status != null) localDeltaStatus['messages'] = status;
  }

  Future<void> _refreshMessagesIncrementalOnce() async {
    if (!isConfigured) return;
    final gen = _sessionGen;
    final seq = ++_messagesRefreshSeq;
    final scopeKey = _currentChatScopeKey();
    final oldWatermark = _syncCursor['messages'] ?? 0;
    final incremental = oldWatermark > 0;
    try {
      final fetched = await _fetchMessagePages(
        afterSeq: incremental ? oldWatermark : 0,
        gen: gen,
        seq: seq,
        scopeKey: scopeKey,
      );
      if (fetched == null) return;
      // 取得当前成员的队列（账号/成员变化会切换队列并按需清空临时视图）。
      await _ensureChatQueue();
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      final rawRows = fetched.rows;
      // 没有可信水位或旧协议回退：按完整基线整表替换。
      final fullBaseline = !incremental || fetched.legacy;
      if (fullBaseline) {
        final merged = await _mergeChatRowsInMemory(rawRows, replace: true);
        if (_chatRefreshStale(gen, seq, scopeKey)) return;
        _messageTombstones = merged.tombstones;
        messages = merged.rows;
        _sortMessagesForDisplay();
        final fetchedMax = fetched.maxSeq ?? maxMessageChangeSeq(rawRows);
        final newWatermark = fetchedMax != null && fetchedMax > oldWatermark
            ? fetchedMax
            : oldWatermark;
        await _commitLocalDelta(
          'family_messages',
          rawRows,
          replace: true,
          afterSeq: newWatermark,
          upperBound: null,
          permVersion: null,
        );
        _mirrorFamilyMessagesDeltaStatus();
        if (_chatRefreshStale(gen, seq, scopeKey)) return;
        try {
          await _saveCache(resources: const <String>{'messages'});
        } catch (e) {
          if (_chatRefreshStale(gen, seq, scopeKey)) return;
          messagesRefreshFailed = true;
          messagesRefreshError = '缓存写入失败：$e';
          debugPrint('保存 messages 缓存失败：$e');
          return;
        }
        if (_chatRefreshStale(gen, seq, scopeKey)) return;
        if (newWatermark > oldWatermark) {
          _syncCursor['messages'] = newWatermark;
          await _persistSyncCursorSerialized();
        }
        if (_chatRefreshStale(gen, seq, scopeKey)) return;
        messagesRefreshFailed = false;
        messagesRefreshError = null;
        lastMessagesSyncedAt = DateTime.now();
        notifyListeners();
        return;
      }

      // 增量：合并 → 本地库事务增量 → 资源缓存 → 水位推进 → 通知。
      final merged = await _mergeChatRowsInMemory(rawRows, replace: false);
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      _messageTombstones = merged.tombstones;
      final int? observedMax =
          (merged.maxSeq != null &&
              (fetched.maxSeq == null || merged.maxSeq! > fetched.maxSeq!))
          ? merged.maxSeq
          : fetched.maxSeq;
      final newWatermark = observedMax != null && observedMax > oldWatermark
          ? observedMax
          : oldWatermark;
      final failureStateChanged =
          messagesRefreshFailed || messagesRefreshError != null;

      if (!merged.changed) {
        // 空增量 / 无可见变化：不重排、不写缓存、不写本地库、不通知。
        messagesRefreshFailed = false;
        messagesRefreshError = null;
        lastMessagesSyncedAt = DateTime.now();
        if (newWatermark > oldWatermark) {
          _syncCursor['messages'] = newWatermark;
          await _persistSyncCursorSerialized();
        }
        if (failureStateChanged) notifyListeners();
        return;
      }

      messages = merged.rows;
      _sortMessagesForDisplay();
      await _commitLocalDelta(
        'family_messages',
        rawRows,
        replace: false,
        afterSeq: newWatermark,
        upperBound: null,
        permVersion: null,
      );
      _mirrorFamilyMessagesDeltaStatus();
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      try {
        await _saveCache(resources: const <String>{'messages'});
      } catch (e) {
        if (_chatRefreshStale(gen, seq, scopeKey)) return;
        messagesRefreshFailed = true;
        messagesRefreshError = '缓存写入失败：$e';
        debugPrint('保存 messages 缓存失败：$e');
        return;
      }
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      if (newWatermark > oldWatermark) {
        _syncCursor['messages'] = newWatermark;
        await _persistSyncCursorSerialized();
      }
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      messagesRefreshFailed = false;
      messagesRefreshError = null;
      lastMessagesSyncedAt = DateTime.now();
      notifyListeners();
    } catch (e) {
      if (_chatRefreshStale(gen, seq, scopeKey)) return;
      messagesRefreshFailed = true;
      messagesRefreshError = e.toString();
      debugPrint('刷新家庭留言失败：$e');
    }
  }

  bool _chatRowEquals(Map<String, dynamic> a, Map<String, dynamic> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      final other = b[entry.key];
      if (entry.value == other) continue;
      if (entry.value is List && other is List) {
        if (entry.value.length != other.length) return false;
        for (var i = 0; i < entry.value.length; i++) {
          if (entry.value[i] != other[i]) return false;
        }
        continue;
      }
      if (entry.value?.toString() != other?.toString()) return false;
    }
    return true;
  }

  bool _chatRowsEqual(
    List<Map<String, dynamic>> a,
    List<Map<String, dynamic>> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_chatRowEquals(a[i], b[i])) return false;
    }
    return true;
  }

  /// 服务端原始行 → 内存合并（不写缓存/本地库/游标）。
  ///
  /// [replace] 为 true：完整基线（去重、排除软删并记墓碑、保留本机待发气泡、
  /// 按 `_serverRowMatchesEntry` 结算队列项）；为 false：按
  /// [applyMessageDelta] 做版本安全增量合并（删除优先、旧活跃行不复活、受保护待发气泡不被覆盖）。
  Future<_ChatMergeResult> _mergeChatRowsInMemory(
    List<Map<String, dynamic>> rawRows, {
    required bool replace,
  }) async {
    final q = await _ensureChatQueue();
    final prevRows = List<Map<String, dynamic>>.of(messages);
    final prevById = <String, Map<String, dynamic>>{};
    for (final m in prevRows) {
      final id = m['id']?.toString() ?? '';
      if (id.isNotEmpty && !prevById.containsKey(id)) prevById[id] = m;
    }
    final tombstones = Map<String, Map<String, dynamic>>.of(_messageTombstones);
    final resolvedIds = <String>{};

    if (replace) {
      // 去重（同 id 取较新版本，顺序保持首次出现位置）。
      final byId = <String, Map<String, dynamic>>{};
      final order = <String>[];
      for (final r in rawRows) {
        final id = r['id']?.toString() ?? '';
        if (id.isEmpty) continue;
        final existing = byId[id];
        if (existing == null) {
          order.add(id);
          byId[id] = Map<String, dynamic>.from(r);
        } else if (isMessageRowNewerOrEqual(r, existing)) {
          byId[id] = Map<String, dynamic>.from(r);
        }
      }
      final serverRows = <Map<String, dynamic>>[];
      final activeById = <String, Map<String, dynamic>>{};
      for (final id in order) {
        final row = byId[id]!;
        if (isDeletedMessageRow(row)) {
          tombstones[id] = Map<String, dynamic>.from(row);
          continue;
        }
        final tomb = tombstones[id];
        if (tomb != null) {
          if (!isMessageRowNewerOrEqual(row, tomb)) continue;
          tombstones.remove(id);
        }
        serverRows.add(row);
        activeById[id] = row;
      }
      for (final e in q.entries.toList()) {
        final found = activeById[e.id];
        if (found != null && _serverRowMatchesEntry(found, e)) {
          await q.remove(e.id);
          _localSendOrder.remove(e.id);
          resolvedIds.add(e.id);
        }
      }
      final next = <Map<String, dynamic>>[];
      final seenIds = <String>{};
      for (final row in serverRows) {
        final id = row['id']?.toString() ?? '';
        final merged = Map<String, dynamic>.from(row);
        if (_pinsInFlight.contains(id)) {
          final prev = prevById[id];
          if (prev != null) {
            merged['is_pinned'] = prev['is_pinned'];
            merged['pinned_by'] = prev['pinned_by'];
            merged['pinned_at'] = prev['pinned_at'];
          }
        }
        next.add(merged);
        seenIds.add(id);
      }
      final pendingHandled = <String>{};
      for (final e in q.entries) {
        if (seenIds.contains(e.id) || resolvedIds.contains(e.id)) continue;
        final prev = prevById[e.id];
        final local = _localRowFromEntry(e);
        next.add(
          prev != null && prev['_local_pending'] == true
              ? <String, dynamic>{...prev, ...local}
              : local,
        );
        pendingHandled.add(e.id);
      }
      // 现存 `_local_pending` 行（队列已无记录但尚未被服务端确认）同样保留。
      for (final m in prevRows) {
        if (m['_local_pending'] != true) continue;
        final id = m['id']?.toString() ?? '';
        if (id.isEmpty ||
            seenIds.contains(id) ||
            resolvedIds.contains(id) ||
            pendingHandled.contains(id)) {
          continue;
        }
        next.add(Map<String, dynamic>.from(m));
        pendingHandled.add(id);
      }
      final maxSeq = maxMessageChangeSeq(rawRows);
      return _ChatMergeResult(
        rows: next,
        changed: !_chatRowsEqual(prevRows, next),
        tombstones: tombstones,
        resolvedIds: resolvedIds,
        maxSeq: maxSeq,
      );
    }

    // 增量合并：仅匹配到且内容/归属一致的活跃服务端行才结算队列项。
    final activeById = <String, Map<String, dynamic>>{};
    for (final r in rawRows) {
      if (isDeletedMessageRow(r)) continue;
      final id = r['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final existing = activeById[id];
      if (existing == null || isMessageRowNewerOrEqual(r, existing)) {
        activeById[id] = r;
      }
    }
    for (final e in q.entries.toList()) {
      final found = activeById[e.id];
      if (found != null && _serverRowMatchesEntry(found, e)) {
        await q.remove(e.id);
        _localSendOrder.remove(e.id);
        resolvedIds.add(e.id);
      }
    }
    final protectedIds = <String>{
      for (final e in q.entries) e.id,
      for (final m in prevRows)
        if (m['_local_pending'] == true &&
            !resolvedIds.contains(m['id']?.toString() ?? ''))
          m['id']?.toString() ?? '',
    }..remove('');

    final outcome = applyMessageDelta(
      current: prevRows,
      deltaRows: rawRows,
      protectedIds: protectedIds,
      existingTombstones: _messageTombstones,
    );
    final next = List<Map<String, dynamic>>.of(outcome.rows);
    var changed = outcome.changed || resolvedIds.isNotEmpty;

    // 置顶在途：保留本地已提交/回滚中的置顶字段，不被期间拉到的旧行覆盖。
    for (var i = 0; i < next.length; i++) {
      final id = next[i]['id']?.toString() ?? '';
      if (!_pinsInFlight.contains(id)) continue;
      final prev = prevById[id];
      if (prev == null) continue;
      final cur = next[i];
      final patched = <String, dynamic>{
        ...cur,
        'is_pinned': prev['is_pinned'],
        'pinned_by': prev['pinned_by'],
        'pinned_at': prev['pinned_at'],
      };
      if (!_chatRowEquals(cur, patched)) {
        next[i] = patched;
        changed = true;
      }
    }
    // 队列中仍未确认的条目必须保留气泡行（队列是最新状态来源）。
    for (final e in q.entries) {
      final idx = next.indexWhere((m) => m['id']?.toString() == e.id);
      final local = _localRowFromEntry(e);
      if (idx < 0) {
        next.add(local);
        changed = true;
      } else {
        final merged = <String, dynamic>{...next[idx], ...local};
        if (!_chatRowEquals(next[idx], merged)) {
          next[idx] = merged;
          changed = true;
        }
      }
    }
    int? deltaMax = maxMessageChangeSeq(rawRows);
    if (outcome.maxSeq != null &&
        (deltaMax == null || outcome.maxSeq! > deltaMax)) {
      deltaMax = outcome.maxSeq;
    }
    return _ChatMergeResult(
      rows: next,
      changed: changed,
      tombstones: outcome.nextTombstones,
      resolvedIds: resolvedIds,
      maxSeq: deltaMax,
    );
  }

  /// 全量同步/批量路径的 messages 合并入口（与聊天刷新共用同一套内存合并逻辑）。
  Future<void> _applyChatSyncMerge(
    List<Map<String, dynamic>> rawRows, {
    required bool replace,
  }) async {
    final merged = await _mergeChatRowsInMemory(rawRows, replace: replace);
    _messageTombstones = merged.tombstones;
    messages = merged.rows;
    _sortMessagesForDisplay();
  }

  // ===== v3 P1：课表 / 考试 / 月度预算 / 收件箱转化 / 订阅续费转记账 / 个人设置 =====

  /// 2026-2027 中国法定节假日静态兜底表（含国务院公布的调休连休）。
  ///
  /// v2.0 起已退役为**兜底数据**：动态节假日由 `utils/solar_terms.dart` 按农历/节气生成
  /// （覆盖 1900–2100，见 [cnHolidaySetFor]），2028+ 不再依赖本表；保留本常量仅为兼容旧
  /// 引用/测试，并在动态核心日之外补齐 2026-2027 已公布的连休跨度（算法无法推导调休）。
  static const Set<String> kCnHolidays = {
    '2026-01-01',
    '2026-01-02',
    '2026-01-03',
    '2026-02-15',
    '2026-02-16',
    '2026-02-17',
    '2026-02-18',
    '2026-02-19',
    '2026-02-20',
    '2026-02-21',
    '2026-02-22',
    '2026-02-23',
    '2026-04-04',
    '2026-04-05',
    '2026-04-06',
    '2026-05-01',
    '2026-05-02',
    '2026-05-03',
    '2026-05-04',
    '2026-05-05',
    '2026-06-19',
    '2026-06-20',
    '2026-06-21',
    '2026-09-25',
    '2026-09-26',
    '2026-09-27',
    '2026-10-01',
    '2026-10-02',
    '2026-10-03',
    '2026-10-04',
    '2026-10-05',
    '2026-10-06',
    '2026-10-07',
    '2027-01-01',
    '2027-01-02',
    '2027-01-03',
  };

  static final Map<int, Set<String>> _cnHolidaySetCache = <int, Set<String>>{};

  /// v2.0：某年法定节假日集合（动态农历/节气核心日 ∪ 旧静态表该年连休条目）。
  /// 2028+ 完全由动态算法生成；调休连休需国务院公布，不在此推导。
  static Set<String> cnHolidaySetFor(int year) {
    final cached = _cnHolidaySetCache[year];
    if (cached != null) return cached;
    final out = <String>{...st.cnHolidaySetForYear(year)};
    final prefix = '$year-';
    for (final d in kCnHolidays) {
      if (d.startsWith(prefix)) out.add(d);
    }
    final frozen = Set<String>.unmodifiable(out);
    _cnHolidaySetCache[year] = frozen;
    return frozen;
  }

  /// v2.0：跨年场景使用（todayCourses / 首页 / 小组件）——相邻三年节假日并集。
  static Set<String> cnHolidaysAround(DateTime now) => <String>{
    ...cnHolidaySetFor(now.year - 1),
    ...cnHolidaySetFor(now.year),
    ...cnHolidaySetFor(now.year + 1),
  };

  /// 每节课参考开始/结束时间（第 1~12 节），数据源统一在 utils/course_time.dart；
  /// 保留这两个字段名供 schedule_page / today_page 直接读取。
  static const Map<int, String> kPeriodStartTimes = ct.kPeriodStartTimes;
  static const Map<int, String> kPeriodEndTimes = ct.kPeriodEndTimes;

  int get currentWeekNumber => ct.weekNumberFor(DateTime.now(), termStartDate);

  /// 今天是否为法定节假日（动态农历/节气判定 + 2026-2027 静态连休兜底）。
  bool get isTodayHoliday {
    final now = DateTime.now();
    return st.isCnHoliday(now) || ct.isHoliday(now, kCnHolidays);
  }

  /// 当前成员本人的课程列表（用于课表页/首页「我的课表」与今日课程提示）。
  ///
  /// 与首页 [homeOwnCourses] 完全同一口径：只认规范化后 `owner_id == 当前成员 id`
  /// 的课程，不回退到家庭全量课程。
  /// - 尚未识别成员（id 为空）：返回空列表，不把任何课程当成本人的；
  /// - 当前成员名下没有课程：返回空列表，由调用方展示空态；
  /// - `owner_id` 为空的历史行视作家庭共享历史，不属于任何成员，不出现在「我的」。
  List<Map<String, dynamic>> get myCourses {
    final myId = (currentMember?['id']?.toString() ?? '').trim();
    if (myId.isEmpty) return const <Map<String, dynamic>>[];
    return courses
        .where((c) => (c['owner_id']?.toString() ?? '').trim() == myId)
        .toList();
  }

  /// 今日有效课程（按当前周次与单双周过滤，法定节假日返回空）
  List<Map<String, dynamic>> get todayCourses {
    final now = DateTime.now();
    return ct.coursesForDay(
      now: now,
      courses: myCourses,
      termStartDate: termStartDate,
      holidays: cnHolidaysAround(now),
    );
  }

  /// 当前正在上的课（连堂课按「起始节开始 ~ 结束节结束」判定，课间不切换）。
  Map<String, dynamic>? get nowCourseToday {
    final list = todayCourses;
    if (list.isEmpty) return null;
    return ct.ongoingCourseAt(list, ct.minuteOfDay(DateTime.now()));
  }

  /// 今日下一节课（正在上课时返回当前这门，直到结束节结束时刻才切换；
  /// 缺作息表时返回节次信息而不虚构 08:00）。
  Map<String, dynamic>? get nextCourseToday {
    final list = todayCourses;
    if (list.isEmpty) return null;
    return ct.nextCourseAt(list, ct.minuteOfDay(DateTime.now()));
  }

  Future<void> addCourse({
    required String name,
    String teacher = '',
    String location = '',
    required int weekday,
    required int startPeriod,
    required int endPeriod,
    int startWeek = 1,
    int endWeek = 18,
    String parity = 'all',
    String color = '#1E6F5C',
  }) async {
    // 新课程归当前成员：本地乐观行立即带 owner_id，这样「我的课表」能马上看到；
    // 服务端同样会强制 owner_id=当前成员（未知成员时不带，由服务端落库）。
    final ownerId = (currentMember?['id']?.toString() ?? '').trim();
    await _optimisticUpsert('courses', {
      'id': _uuid.v4(),
      if (ownerId.isNotEmpty) 'owner_id': ownerId,
      'name': name.trim(),
      'teacher': teacher.trim(),
      'location': location.trim(),
      'weekday': weekday,
      'start_period': startPeriod,
      'end_period': endPeriod,
      'start_week': startWeek,
      'end_week': endWeek,
      'parity': parity,
      'color': color,
    });
  }

  Future<void> addExam({
    required String name,
    required String examDate,
    String notes = '',
  }) async {
    await _optimisticUpsert('exams', {
      'id': _uuid.v4(),
      'name': name.trim(),
      'exam_date': examDate.trim(),
      'notes': notes.trim(),
    });
  }

  /// 未过期的考试，按日期升序
  List<Map<String, dynamic>> get upcomingExams {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final list = exams.where((e) {
      final d = DateTime.tryParse((e['exam_date'] ?? '').toString());
      return d != null && !d.isBefore(today);
    }).toList();
    list.sort(
      (a, b) => (a['exam_date'] ?? '').toString().compareTo(
        (b['exam_date'] ?? '').toString(),
      ),
    );
    return list;
  }

  /// 当前本地账期键 `YYYY-MM`（按设备本地时区，而非 UTC 字符串前缀）。
  String get currentMonthKey => monthKeyLocal(DateTime.now());

  Future<void> upsertBudget({
    required String month,
    required String category,
    required double amount,
  }) async {
    if (!amount.isFinite || amount <= 0) throw ArgumentError('预算金额必须大于零');
    final monthKey = normalizeMonthKey(month);
    if (monthKey == null) throw ArgumentError('预算月份无效');
    final cents = toCents(amount);
    if (cents <= 0) throw ArgumentError('预算金额必须大于零');
    final existing = budgets
        .where(
          (b) =>
              normalizeMonthKey((b['month'] ?? '').toString()) == monthKey &&
              b['category'] == category,
        )
        .toList();
    await _optimisticUpsert('budgets', {
      'id': existing.isNotEmpty ? existing.first['id'] : _uuid.v4(),
      'month': monthKey,
      'category': category.trim(),
      'amount': fromCents(cents),
    });
  }

  /// 本月已确认支出（整数分，按分类汇总；'总预算' 键为当月总支出）。
  /// 账期按设备本地时区的 [月初 00:00, 下月初 00:00) 转 UTC 区间筛选 occurred_at。
  Map<String, int> get currentMonthExpenseCentsByCategory =>
      monthlyExpenseCentsByCategory(transactions, DateTime.now());

  /// 本月已确认支出（元，按分类汇总，含 '总预算' 键表示本月总支出）。
  /// 以整数分聚合后再转回元，避免 0.1+0.2 的浮点累积误差。
  Map<String, double> get currentMonthExpenseByCategory {
    final cents = currentMonthExpenseCentsByCategory;
    return {for (final e in cents.entries) e.key: fromCents(e.value)};
  }

  /// 收件箱条目一键转为待办并标记已处理
  Future<void> convertInboxToTodo(Map<String, dynamic> item) async {
    final content = (item['content'] ?? '').toString().trim();
    if (content.isEmpty) return;
    await _optimisticUpsert('todos', {
      'id': _uuid.v4(),
      'title': content.length > 60 ? '${content.substring(0, 60)}...' : content,
      'source_type': 'manual',
      'is_top_focus': 0,
      'is_completed': 0,
    }, triggerFlush: false);
    await _optimisticUpsert('inbox', {
      'id': item['id'],
      'processed_at': DateTime.now().toUtc().toIso8601String(),
      kInboxOrganizeStatusKey:
          kInboxOrganizeStatusValues[InboxOrganizeStatus.done],
    });
  }

  /// 收件箱条目一键转为里程碑目标并标记已处理
  Future<void> convertInboxToGoal(Map<String, dynamic> item) async {
    final content = (item['content'] ?? '').toString().trim();
    if (content.isEmpty) return;
    await _optimisticUpsert('goals', {
      'id': _uuid.v4(),
      'title': content.length > 40 ? '${content.substring(0, 40)}...' : content,
      'goal_type': 'milestone',
      'target_value': 1,
      'unit': '项',
      'status': 'active',
    }, triggerFlush: false);
    await _optimisticUpsert('inbox', {
      'id': item['id'],
      'processed_at': DateTime.now().toUtc().toIso8601String(),
      kInboxOrganizeStatusKey:
          kInboxOrganizeStatusValues[InboxOrganizeStatus.done],
    });
  }

  /// 开始整理一条收集箱条目：只把「待整理」推进为「处理中」。
  /// 处理中保持不变，已处理绝不降级；在打开带入记账 / 解析行程前调用。
  Future<void> beginInboxHandling(Map<String, dynamic> item) async {
    if (inboxOrganizeStatusOf(item) != InboxOrganizeStatus.pending) return;
    await setInboxOrganizeStatus(item, InboxOrganizeStatus.processing);
  }

  /// 显式切换收集箱整理状态并持久化（乐观更新 + outbox 同步到服务端）。
  /// 待整理 / 处理中会清空 processed_at；已处理会补 processed_at（已有值保留）。
  Future<void> setInboxOrganizeStatus(
    Map<String, dynamic> item,
    InboxOrganizeStatus status,
  ) async {
    final id = item['id'];
    if (id == null || id.toString().isEmpty) return;
    if (inboxOrganizeStatusOf(item) == status) return;
    await _optimisticUpsert('inbox', {
      'id': id,
      ...inboxOrganizePatch(item, status),
    });
  }

  /// 订阅续费一键转记账，并自动顺延下次扣费日期
  Future<bool> renewSubscriptionToLedger(Map<String, dynamic> sub) async {
    final result = await client.commitAction({
      'kind': 'renew',
      'id': sub['id'],
      'date': sub['next_billing_date'],
    });
    await syncAll();
    return result['repeated'] != true;
  }

  /// 提醒排程所依据的成员数据（只读组装，不触发同步或通知）。
  ///
  /// v2.3 B4：统一待核对列表（本机通知 + 待确认流水/入站事件，按明确关联去重）→
  /// 每日 20:30 一条「核对账单」提醒（key pending-review-<yyyy-MM-dd>）；归零后不再产出该项。
  /// 只传 id 与发生时间（用于逾期条数），不把金额/商户等敏感明细交给通知栏。
  Map<String, List<Map<String, dynamic>>> reminderPlanData() => {
    'todos': todos,
    'subscriptions': subscriptions,
    'certificates': certificates,
    'exams': exams,
    'medications': medicationSlots,
    'packages': packages,
    // 家庭代取卡带 reminders（open/accepted/picked_up/urge 各阶段）；
    // 规划器按同一包裹合并、按阶段与成员去重，并丢弃已失效阶段的旧提醒。
    'pickup_cards': pickupCards,
    'chores': chores,
    'pending_reviews': reconcileBoard.cards
        .map(
          (c) => <String, dynamic>{
            'id': c.reviewId.isNotEmpty
                ? c.reviewId
                : (c.txnId.isNotEmpty ? c.txnId : c.eventId),
            'occurred_at': c.occurredAt,
          },
        )
        .toList(),
  };

  /// 给定时刻的本机提醒计划（纯计算，不调用原生、不写网络/本地状态）。
  /// 提醒中心与 [scheduleReminders] 共用这一份生成逻辑，避免展示与实际排程分叉。
  List<Map<String, dynamic>> buildReminderPlan({DateTime? now}) =>
      planReminders(
        now ?? DateTime.now(),
        reminderTypes(memberSettings),
        memberSettings?['quiet_hours'] ?? '22:00-08:00',
        reminderPlanData(),
        currentMember?['id'] ?? '',
        currentMember?['name'] ?? '',
      );

  /// 保存个人档案配置并同步到服务端（换机登录自动恢复）
  Future<bool> scheduleReminders({DateTime? now}) async {
    final plan = buildReminderPlan(now: now);
    return NativeBridge.setReminders(plan);
  }

  Future<bool> saveReminders(Set<String> enabled, String quiet) async {
    final config = {
      'notify_prefs_json': jsonEncode({
        for (final kind in reminderLabels.keys) kind: enabled.contains(kind),
      }),
      'quiet_hours': quiet,
    };
    await client.upsertResource('member-settings', config);
    memberSettings = {...?memberSettings, ...config};
    notifyListeners();
    if (enabled.isNotEmpty) await NativeBridge.enableReminders();
    return scheduleReminders();
  }

  /// 代取卡动作（接手/反馈/催取/撤回/自取/确认/关闭）后刷新这份同步缓存，
  /// 让首页聚焦、家庭责任区与提醒计划立即反映最新阶段（不再为每张卡单独拉详情）。
  Future<void> refreshPickupCards() async {
    try {
      final json = await client.requestJson(
        'GET',
        '/api/pickup-cards?role=all&limit=100',
      );
      final rows = json['cards'];
      if (rows is! List) return;
      final normalized = jsonDecode(jsonEncode(rows)) as List;
      pickupCards = normalized.cast<Map<String, dynamic>>();
      notifyListeners();
      await _saveCache(resources: const <String>{'pickup-cards'});
      if (reminderTypes(memberSettings).isNotEmpty ||
          memberSettings?['notify_prefs_json'] != null) {
        await scheduleReminders();
      }
    } catch (e) {
      debugPrint('刷新家庭代取卡失败：$e');
    }
  }

  // ===== v2.0：场景自动推断（角色 / 情境拆分、可撤销、学习） =====

  static const String _kSceneAutoPrefs = 'scene_auto';
  static const String _kExplicitRolePrefs = 'explicit_role';
  static const String _kScenePolicyPrefs = 'scene_auto_policy_v1';
  static const String _kManualContextScenesPrefs = 'scene_manual_contexts_v1';
  static const String _kSceneNoticePrefs = 'scene_switch_notice_v1';

  Future<SharedPreferences> _scenePrefs() async {
    final cached = _prefsCache;
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    _prefsCache = prefs;
    return prefs;
  }

  String _encodeScenePolicy(AutoSwitchPolicy p) => jsonEncode(<String, dynamic>{
    'minConfidence': p.minConfidence,
    'disabledContexts': p.disabledContexts.toList(),
    'undoCounts': p.undoCounts,
  });

  AutoSwitchPolicy _decodeScenePolicy(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const AutoSwitchPolicy();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const AutoSwitchPolicy();
      final rawMin = decoded['minConfidence'];
      final minC = rawMin is num ? rawMin.toDouble() : 0.6;
      final disabled = <String>{};
      final rawDisabled = decoded['disabledContexts'];
      if (rawDisabled is List) {
        for (final e in rawDisabled) {
          final v = e.toString().trim();
          if (v.isNotEmpty) disabled.add(v);
        }
      }
      final counts = <String, int>{};
      final rawCounts = decoded['undoCounts'];
      if (rawCounts is Map) {
        rawCounts.forEach((k, v) {
          if (v is num) counts[k.toString()] = v.toInt();
        });
      }
      return AutoSwitchPolicy(
        minConfidence: minC.clamp(0.0, 1.0).toDouble(),
        disabledContexts: disabled,
        undoCounts: counts,
      );
    } catch (_) {
      return const AutoSwitchPolicy();
    }
  }

  Map<String, String> _decodeSceneMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, String>{};
      final out = <String, String>{};
      decoded.forEach((k, v) {
        final key = k.toString().trim();
        final val = v.toString().trim();
        if (key.isNotEmpty && val.isNotEmpty) out[key] = val;
      });
      return out;
    } catch (_) {
      return <String, String>{};
    }
  }

  Future<void> _persistScenePolicy(SharedPreferences prefs) async {
    await prefs.setString(_kScenePolicyPrefs, _encodeScenePolicy(scenePolicy));
  }

  Future<void> _persistSceneManual(SharedPreferences prefs) async {
    await prefs.setString(
      _kManualContextScenesPrefs,
      jsonEncode(manualContextScenes),
    );
  }

  Future<void> _persistSceneNotice(SharedPreferences prefs) async {
    final notice = sceneSwitchNotice;
    if (notice == null) {
      await prefs.remove(_kSceneNoticePrefs);
    } else {
      await prefs.setString(_kSceneNoticePrefs, jsonEncode(notice.toJson()));
    }
  }

  Future<void> _persistSceneState() async {
    final prefs = await _scenePrefs();
    await prefs.setString('scene_mode', sceneMode);
    await _persistScenePolicy(prefs);
    await _persistSceneManual(prefs);
    await _persistSceneNotice(prefs);
  }

  DateTime? _localDateOf(dynamic raw) {
    if (raw == null) return null;
    if (raw is DateTime) return raw.isUtc ? raw.toLocal() : raw;
    final text = raw.toString().trim();
    if (text.isEmpty) return null;
    final direct = DateTime.tryParse(text);
    if (direct != null) return direct.isUtc ? direct.toLocal() : direct;
    return parseServerTime(text);
  }

  bool _sameLocalDay(DateTime? a, DateTime b) =>
      a != null && a.year == b.year && a.month == b.month && a.day == b.day;

  /// 今日到期未完成待办数量（未删除、未完成、due_date 命中今天）。
  int _todosDueOn(DateTime at) {
    var count = 0;
    for (final t in todos) {
      final deleted = (t['deleted_at'] ?? '').toString().trim();
      if (deleted.isNotEmpty && deleted != 'null' && deleted != '0') continue;
      final done = t['is_completed'];
      if (done == 1 || done == true || done == '1' || done == 'true') continue;
      if (_sameLocalDay(_localDateOf(t['due_date']), at)) count++;
    }
    return count;
  }

  /// 今日是否有家庭聊天活动（用于晚间家庭时段判断）。
  bool _hasFamilyActivityOn(DateTime at) {
    for (final m in messages) {
      if (_sameLocalDay(_localDateOf(m['created_at']), at)) return true;
    }
    return false;
  }

  /// 当前时间是否落在今天某门课的节次时间内（本地课表 + 节次时间表；缺表时按 8–21 点近似）。
  bool _hasClassNowAt(DateTime at) {
    final mine = myCourses;
    final pool = mine.isNotEmpty ? mine : courses;
    if (pool.isEmpty) return false;
    final holidays = cnHolidaySetFor(at.year);
    final list = ct.coursesForDay(
      now: at,
      courses: pool,
      termStartDate: termStartDate,
      holidays: holidays,
    );
    if (list.isEmpty) return false;
    final minute = ct.minuteOfDay(at);
    for (final c in list) {
      final status = ct.CourseSlot.fromCourse(c).statusAt(minute);
      if (status == ct.CourseTiming.ongoing) return true;
      if (status == ct.CourseTiming.unknown && at.hour >= 8 && at.hour <= 21) {
        return true;
      }
    }
    return false;
  }

  /// 今天是否有班次（近似：有排班模板且工作日 8:00–18:00；复杂排班交由 inferContext 处理）。
  bool _hasShiftNowAt(DateTime at) {
    if (shiftTemplates.isEmpty) return false;
    final weekday = at.weekday;
    if (weekday == DateTime.saturday || weekday == DateTime.sunday) {
      return false;
    }
    final h = at.hour + at.minute / 60.0;
    return h >= 8 && h < 18;
  }

  /// 推断长期角色与当前情境，并在 `sceneAuto` 开启时按策略自动切换 `sceneMode`。
  ///
  /// - 角色由本地数据信号 + 显式角色选择决定；情境由时间、节假日、课程/班次/待办、
  ///   家庭聊天等本地信号决定（不触网、不上传位置）。
  /// - 手动偏好（`manualContextScenes[context]`）对该情境直接生效且不弹提示；
  /// - 自动切换会生成 `sceneSwitchNotice` 供首页一行提示与撤销；
  /// - `persist=false` 可用于纯计算场景（不写 SharedPreferences）。
  Future<void> refreshSceneContext({DateTime? now, bool persist = true}) async {
    final at = now ?? DateTime.now();
    final roleInf = inferRole(
      RoleSignals(
        hasShiftTemplates: shiftTemplates.isNotEmpty,
        hasCourses: courses.isNotEmpty,
        hasHomework: homework.isNotEmpty,
        hasExams: exams.isNotEmpty,
        hasGrades: grades.isNotEmpty,
        familyMemberCount: familyMembers.length,
        hasFamilyChores: chores.isNotEmpty,
        hasFamilyMedications: medications.isNotEmpty,
        explicitRole: LifeRole.fromKey(explicitRole),
      ),
    );
    _inferredRole = roleInf;
    final inf = inferContext(
      ContextInput(
        now: at,
        role: roleInf.role,
        hasClassNow: _hasClassNowAt(at),
        hasWorkScheduleNow: false,
        hasShiftNow: _hasShiftNowAt(at),
        todosDueToday: _todosDueOn(at),
        hasFamilyActivityEvening: _hasFamilyActivityOn(at),
        isHoliday: st.isCnHoliday(at),
      ),
    );
    _inferredContext = inf;

    if (!sceneAuto) {
      // 自动切换关闭：只更新推断结果，不改 sceneMode、不清旧提示。
      notifyListeners();
      return;
    }

    final currentNorm = normalizeLifeSceneKey(sceneMode);
    final manualRaw = manualContextScenes[inf.context.key];
    final manualTarget = manualRaw == null
        ? null
        : normalizeLifeSceneKey(manualRaw);
    final autoTarget = normalizeLifeSceneKey(inf.sceneKey);
    final target = manualTarget ?? autoTarget;

    var changed = false;
    String? nextSceneMode;
    SceneSwitchNotice? nextNotice = sceneSwitchNotice;
    var noticeDirty = false;

    if (target == currentNorm) {
      // 已在目标场景：清掉可能残留的旧提示（避免切回后仍显示）。
      if (sceneSwitchNotice != null) {
        nextNotice = null;
        noticeDirty = true;
        changed = true;
      }
    } else if (manualTarget != null) {
      // 该情境已有用户手动偏好：直接生效，不弹提示。
      nextSceneMode = manualTarget;
      if (sceneSwitchNotice != null) {
        nextNotice = null;
        noticeDirty = true;
      }
      changed = true;
    } else if (scenePolicy.shouldSwitch(inf, currentScene: currentNorm)) {
      nextSceneMode = inf.sceneKey;
      nextNotice = SceneSwitchNotice(
        contextKey: inf.context.key,
        contextLabel: inf.context.label,
        reason: inf.reason,
        fromScene: sceneMode,
        toScene: inf.sceneKey,
      );
      noticeDirty = true;
      changed = true;
    } else if (sceneSwitchNotice != null) {
      // 未触发切换：旧提示已过期，清掉。
      nextNotice = null;
      noticeDirty = true;
      changed = true;
    }

    if (nextSceneMode != null) sceneMode = nextSceneMode;
    if (noticeDirty) sceneSwitchNotice = nextNotice;

    if (changed && persist) {
      final prefs = await _scenePrefs();
      if (nextSceneMode != null) {
        await prefs.setString('scene_mode', sceneMode);
      }
      await _persistSceneNotice(prefs);
    }
    notifyListeners();
  }

  /// 撤销最近一次自动切换：恢复 fromScene，并记录该情境一次撤销；
  /// 同一情境连续两次撤销后策略会禁用该情境自动切换（`AutoSwitchPolicy.afterUndo`）。
  /// 返回是否确实撤销了一次切换（无提示时返回 false）。
  bool undoSceneSwitch() {
    final notice = sceneSwitchNotice;
    if (notice == null) return false;
    sceneMode = notice.fromScene;
    scenePolicy = scenePolicy.afterUndo(notice.contextKey);
    sceneSwitchNotice = null;
    final prefs = _prefsCache;
    if (prefs != null) {
      // 同步更新 SharedPreferences 内存缓存，磁盘写入异步完成（不阻塞 UI）。
      final f1 = prefs.setString('scene_mode', sceneMode);
      final f2 = prefs.setString(
        _kScenePolicyPrefs,
        _encodeScenePolicy(scenePolicy),
      );
      final f3 = prefs.remove(_kSceneNoticePrefs);
      unawaited(Future.wait<bool>(<Future<bool>>[f1, f2, f3]));
    } else {
      unawaited(_persistSceneState());
    }
    notifyListeners();
    return true;
  }

  /// 确认（关闭）当前自动切换提示：视为认可该情境切换，清零该情境撤销计数。
  Future<void> confirmSceneSwitch() async {
    final notice = sceneSwitchNotice;
    if (notice == null) return;
    scenePolicy = scenePolicy.afterManualChange(notice.contextKey);
    sceneSwitchNotice = null;
    final prefs = await _scenePrefs();
    await _persistScenePolicy(prefs);
    await prefs.remove(_kSceneNoticePrefs);
    notifyListeners();
  }

  /// 开启/关闭情境自动切换：开启时立即按当前数据推断一次；关闭时清掉旧提示。
  Future<void> setSceneAuto(bool enabled) async {
    sceneAuto = enabled;
    final prefs = await _scenePrefs();
    await prefs.setBool(_kSceneAutoPrefs, enabled);
    if (!enabled) {
      sceneSwitchNotice = null;
      await prefs.remove(_kSceneNoticePrefs);
      notifyListeners();
    } else {
      await refreshSceneContext();
    }
  }

  /// 显式选择长期角色（null / '' = 自动推断），立即重新推断。
  Future<void> setExplicitRole(String? role) async {
    explicitRole = LifeRole.fromKey(role)?.key ?? '';
    final prefs = await _scenePrefs();
    await prefs.setString(_kExplicitRolePrefs, explicitRole);
    await refreshSceneContext();
  }

  /// 记住「当前情境 → 手动选择的场景」偏好（学习）：之后同情境直接采用、不弹提示。
  /// 不修改 `sceneAuto`；同时清零该情境撤销计数（视为用户认可）。
  Future<void> rememberManualScene(String sceneKey) async {
    final ctxKey = _inferredContext?.context.key ?? '';
    if (ctxKey.isEmpty) return;
    manualContextScenes = <String, String>{
      ...manualContextScenes,
      ctxKey: normalizeLifeSceneKey(sceneKey),
    };
    scenePolicy = scenePolicy.afterManualChange(ctxKey);
    final clearNotice = sceneSwitchNotice?.contextKey == ctxKey;
    if (clearNotice) sceneSwitchNotice = null;
    final prefs = await _scenePrefs();
    await _persistSceneManual(prefs);
    await _persistScenePolicy(prefs);
    if (clearNotice) await prefs.remove(_kSceneNoticePrefs);
    notifyListeners();
  }

  Future<void> saveMemberSettings({
    String? nextSceneMode,
    double? nextFontScale,
    String? nextTermStartDate,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    _prefsCache = prefs;
    final prevSceneMode = sceneMode;
    final prevFontScale = fontScale;
    if (nextSceneMode != null) {
      sceneMode = nextSceneMode;
      await prefs.setString('scene_mode', sceneMode);
      if (nextFontScale == null) {
        fontScale = sceneMode == 'elder' ? 1.22 : 1.0;
        await prefs.setDouble('font_scale', fontScale);
      }
    }
    if (nextFontScale != null) {
      fontScale = nextFontScale;
      await prefs.setDouble('font_scale', fontScale);
    }
    if (nextTermStartDate != null && nextTermStartDate.length == 10) {
      termStartDate = nextTermStartDate;
      await prefs.setString('term_start_date', termStartDate);
    }
    // v2.0：用户手动切换场景时记住当前情境偏好（学习）；原有 scene/font 语义不变。
    if (nextSceneMode != null && nextSceneMode != prevSceneMode) {
      await rememberManualScene(nextSceneMode);
    }
    // v2.1 P1-B §8 D：字号实际变化才递增全局外观版本号（仅切换学期等不触发壳重建）。
    if (fontScale != prevFontScale) _notifyGlobalUi();
    notifyListeners();

    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'scene_mode': sceneMode,
        'font_scale': fontScale,
        'term_start_date': termStartDate,
        'weather_city': regionWeatherCity(region),
        'interest_tags_json': jsonEncode(customBriefingTopics),
      });
    }
  }

  /// 保存用户自定义简报抓取配置（主题 + 条数 + 自定义链接）并同步云端
  Future<void> saveCustomBriefingConfig({
    required List<String> topics,
    required List<String> urls,
    required int newsCount,
  }) async {
    customBriefingTopics = topics
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toSet()
        .toList();
    customBriefingUrls = urls
        .map((u) => u.trim())
        .where((u) => u.startsWith('http'))
        .toSet()
        .toList();
    briefingNewsCount = newsCount.clamp(6, 25);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('custom_briefing_topics', customBriefingTopics);
    await prefs.setStringList('custom_briefing_urls', customBriefingUrls);
    await prefs.setInt('briefing_news_count', briefingNewsCount);
    notifyListeners();
    if (isConfigured) {
      await client.upsertResource('member-settings', {
        'interest_tags_json': jsonEncode(customBriefingTopics),
      });
    }
  }

  /// 批量导入 AI 识图提取出的课表
  Future<int> importRecognizedCourses(List<Map<String, dynamic>> list) async {
    const palette = [
      '#1E6F5C',
      '#2E7D32',
      '#1565C0',
      '#6A1B9A',
      '#D84315',
      '#00838F',
    ];
    final ownerId = (currentMember?['id']?.toString() ?? '').trim();
    int count = 0;
    for (int i = 0; i < list.length; i++) {
      final c = list[i];
      final name = (c['name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      await _optimisticUpsert('courses', {
        'id': _uuid.v4(),
        if (ownerId.isNotEmpty) 'owner_id': ownerId,
        'name': name,
        'teacher': (c['teacher'] ?? '').toString(),
        'location': (c['location'] ?? '').toString(),
        'weekday': (c['weekday'] as num?)?.toInt() ?? 1,
        'start_period': (c['start_period'] as num?)?.toInt() ?? 1,
        'end_period': (c['end_period'] as num?)?.toInt() ?? 2,
        'start_week': (c['start_week'] as num?)?.toInt() ?? 1,
        'end_week': (c['end_week'] as num?)?.toInt() ?? 18,
        'parity': (c['parity'] ?? 'all').toString(),
        'color': palette[i % palette.length],
      }, triggerFlush: false);
      count++;
    }
    if (count > 0) _flushOutboxInBackground();
    return count;
  }

  // ===== v3 P2：心愿单 / 共享日历 / 购物清单 / 家务轮值 / 成绩 GPA =====

  Future<void> addWishlistItem({
    required String title,
    String url = '',
    String platform = '',
    double? currentPrice,
    double? targetPrice,
  }) async {
    await _optimisticUpsert('wishlist', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'url': url.trim(),
      'platform': platform.trim(),
      'current_price': ?currentPrice,
      'target_price': ?targetPrice,
      'status': 'watching',
    });
  }

  Future<void> updateWishlistPrice(
    Map<String, dynamic> item,
    double nextPrice,
  ) async {
    await _optimisticUpsert('wishlist', {
      'id': item['id'],
      'current_price': nextPrice,
      'price_history_json': jsonEncode([
        if (item['price_history_json'] != null)
          ...jsonDecode(item['price_history_json']) as List
        else if (item['current_price'] != null)
          {
            'price': item['current_price'],
            'at': item['last_checked_at'] ?? item['created_at'],
          },
        {'price': nextPrice, 'at': DateTime.now().toUtc().toIso8601String()},
      ]),
      'last_checked_at': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Future<bool> buyWishlistToLedger(Map<String, dynamic> item) async {
    final result = await client.commitAction({'kind': 'buy', 'id': item['id']});
    await syncAll();
    return result['repeated'] != true;
  }

  Future<void> addFamilyEvent({
    required String title,
    required String eventDate,
    bool repeatYearly = true,
    String category = '纪念日',
    String notes = '',
  }) async {
    await _optimisticUpsert('events', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'event_date': eventDate.trim(),
      'repeat_yearly': repeatYearly ? 1 : 0,
      'category': category,
      'notes': notes.trim(),
    });
  }

  Future<void> addShoppingItem(String title, {String qty = ''}) async {
    await _optimisticUpsert('shopping', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'qty': qty.trim(),
      'added_by': currentMember?['name']?.toString() ?? '家人',
      'is_done': 0,
    });
  }

  Future<void> toggleClaimShopping(Map<String, dynamic> item) async {
    final myName = "id:${currentMember!['id']}";
    final cur = (item['claimed_by'] ?? '').toString();
    await _optimisticUpsert('shopping', {
      'id': item['id'],
      'claimed_by': cur.isNotEmpty ? '' : myName,
    });
  }

  Future<void> toggleDoneShopping(Map<String, dynamic> item) async {
    await _optimisticUpsert('shopping', {
      'id': item['id'],
      'is_done': item['is_done'] == 1 ? 0 : 1,
    });
  }

  // ===== F4「照上次买」：本地草稿确认后写入家庭共享购物清单 =====

  final Map<String, Future<ShoppingReuseWriteResult>> _shoppingReuseInFlight =
      {};

  /// 把用户确认的「照上次买」草稿写入家庭共享购物清单。
  ///
  /// - 提交前再次比对清单指纹，变化返回 `stale`，一项都不写；
  /// - 更新只发送 `id/title/qty`，不发送 `claimed_by`/金额/凭证/完成状态，保留原认领；
  /// - 新增只带商品、标题内规格与数量，`added_by` 为当前成员，不复制旧负责人；
  /// - 走现有乐观更新 + outbox；同批在途调用共享同一个 Future，防止连点重复写入；
  /// - 任一项仍留在 outbox（4xx 或未同步）→ 回滚本批本地乐观改动并返回 `failed`，
  ///   由 UI 保留草稿可重试；新增项 id 在草稿中固定，重试复用同一个 id，不会重复新增。
  Future<ShoppingReuseWriteResult> applyShoppingReuseWrites(
    ShoppingReuseBatch batch,
  ) {
    final writes = <ShoppingReuseWrite>[];
    final seen = <String>{};
    for (final w in batch.writes) {
      if (seen.add('${w.kind.name}:${w.id}')) writes.add(w);
    }
    if (writes.isEmpty) {
      return Future<ShoppingReuseWriteResult>.value(
        const ShoppingReuseWriteResult(
          status: ShoppingReuseWriteStatus.nothing,
        ),
      );
    }
    final key =
        '${batch.baseFingerprint}|'
        '${writes.map((w) => '${w.kind.name}:${w.id}|${w.title}|${w.qty}').join('||')}';
    final active = _shoppingReuseInFlight[key];
    if (active != null) return active;
    final future = _applyShoppingReuseWrites(
      ShoppingReuseBatch(
        baseFingerprint: batch.baseFingerprint,
        writes: writes,
      ),
    );
    _shoppingReuseInFlight[key] = future;
    return future.whenComplete(() {
      if (identical(_shoppingReuseInFlight[key], future)) {
        _shoppingReuseInFlight.remove(key);
      }
    });
  }

  Future<ShoppingReuseWriteResult> _applyShoppingReuseWrites(
    ShoppingReuseBatch batch,
  ) async {
    final writes = batch.writes;
    if (shoppingListFingerprint(shopping) != batch.baseFingerprint) {
      return const ShoppingReuseWriteResult(
        status: ShoppingReuseWriteStatus.stale,
        message: '家庭购物清单已变化，请刷新预览后再确认',
      );
    }
    final before = <String, Map<String, dynamic>>{
      for (final row in shopping)
        '${row['id'] ?? ''}': Map<String, dynamic>.from(row),
    };
    final touched = <String>[];
    // 记录本批入队前的队列，回滚时只撤销本批新入队的条目（防止“提示失败却稍后自动写入”）。
    final preExistingOutbox = Set<OutboxEntry>.identity()
      ..addAll(outbox.entries);

    Future<ShoppingReuseWriteResult> rollback(
      ShoppingReuseWriteStatus status,
      String message,
    ) async {
      await outbox.discardNewEntries(preExistingOutbox);
      await _revertShoppingReuseOptimistic(before, touched);
      return ShoppingReuseWriteResult(
        status: status,
        remaining: writes.length,
        message: message,
      );
    }

    for (final w in writes) {
      final id = w.id.trim();
      final title = w.title.trim();
      final qty = w.qty.trim();
      if (id.isEmpty || title.isEmpty || qty.isEmpty) {
        return rollback(ShoppingReuseWriteStatus.failed, '写入内容不完整，请重新预览后再试');
      }
      if (w.isUpdate) {
        final current = before[id];
        final done =
            current != null &&
            (current['is_done'] == 1 ||
                current['is_done'] == true ||
                current['is_done'] == '1');
        if (current == null || done) {
          return rollback(ShoppingReuseWriteStatus.stale, '原购物项已变化，请刷新预览后再确认');
        }
        // 只提交商品/规格（标题）与数量：claimed_by、is_done 等字段不发送，服务端合并保留。
        await _optimisticUpsert('shopping', <String, dynamic>{
          'id': id,
          'title': title,
          'qty': qty,
        }, triggerFlush: false);
      } else {
        if (before.containsKey(id)) {
          return rollback(
            ShoppingReuseWriteStatus.stale,
            '家庭清单已存在同一项，请刷新预览后再确认',
          );
        }
        await _optimisticUpsert('shopping', <String, dynamic>{
          'id': id,
          'title': title,
          'qty': qty,
          'added_by': currentMember?['name']?.toString() ?? '家人',
          'is_done': 0,
        }, triggerFlush: false);
      }
      touched.add(id);
    }

    try {
      await flushOutbox(includeFailed: false);
    } catch (_) {
      // 网络/超时：本次不假装成功；回滚本地与队列，由用户用同一草稿重试。
      return rollback(ShoppingReuseWriteStatus.failed, '写入未完成，草稿已保留，可重试');
    }

    final queued = <String>{
      for (final e in outbox.entries)
        if (e.resource == 'shopping' && touched.contains(e.id)) e.id,
    };
    if (queued.isEmpty) {
      return ShoppingReuseWriteResult(
        status: ShoppingReuseWriteStatus.done,
        written: writes.length,
      );
    }
    final pending = queued.length;
    return rollback(
      ShoppingReuseWriteStatus.failed,
      '有 $pending 项写入失败，草稿已保留，可重试',
    );
  }

  /// 把本批购物项的本地乐观改动恢复到提交前；本批 outbox 条目由调用方先撤销，
  /// 重试时用草稿里固定的同一个 id 重新入队，不会重复新增。
  Future<void> _revertShoppingReuseOptimistic(
    Map<String, Map<String, dynamic>> before,
    List<String> touched,
  ) async {
    if (touched.isEmpty) return;
    final ids = touched.toSet();
    final restored = <String>{};
    final next = <Map<String, dynamic>>[];
    for (final row in shopping) {
      final id = '${row['id'] ?? ''}';
      if (!ids.contains(id)) {
        next.add(row);
        continue;
      }
      if (!restored.add(id)) continue;
      final old = before[id];
      if (old != null) next.add(Map<String, dynamic>.from(old));
      // before 中不存在的（本批新增）直接丢弃，回到“未添加”。
    }
    shopping = next;
    await _saveCache();
    notifyListeners();
  }

  String memberDisplay(String value) {
    if (!value.startsWith('id:')) return value;
    for (final m in familyMembers) {
      if (m['id'] == value.substring(3)) return m['name'] ?? '家人';
    }
    return '原成员';
  }

  String memberReference(String value) {
    final matches = familyMembers.where((m) => m['name'] == value);
    return matches.length == 1 ? "id:${matches.single['id']}" : value;
  }

  Future<void> addChore({
    required String title,
    required List<String> rotation,
    String notes = '',
  }) async {
    final now = DateTime.now();
    final monday = now.subtract(Duration(days: now.weekday - 1));
    final anchor =
        '${monday.year}-${monday.month.toString().padLeft(2, '0')}-${monday.day.toString().padLeft(2, '0')}';
    await _optimisticUpsert('chores', {
      'id': _uuid.v4(),
      'title': title.trim(),
      'rotation_json': jsonEncode(rotation.map(memberReference).toList()),
      'week_anchor': anchor,
      'notes': notes.trim(),
    });
  }

  Future<void> addGrade({
    required String courseName,
    required double score,
    required double credit,
    String semester = '2026秋',
  }) async {
    await _optimisticUpsert('grades', {
      'id': _uuid.v4(),
      'course_name': courseName.trim(),
      'score': score,
      'credit': credit,
      'semester': semester.trim(),
    });
  }

  // ===== 用药提醒 / 快递包裹 / 24 节气 / 月度洞察 =====

  /// 2026-2027 二十四节气静态表（已退役：仅兼容旧引用/测试）。
  /// v2.0 起 [upcomingSolarTermHint] 改用 `utils/solar_terms.dart` 天文公式动态计算
  /// （覆盖 1900–2100），不再受 2027-06 到期限制。
  static const List<(String, String)> kSolarTerms = [
    ('2026-12-22', '冬至'),
    ('2027-01-05', '小寒'),
    ('2027-01-20', '大寒'),
    ('2027-02-04', '立春'),
    ('2027-02-19', '雨水'),
    ('2027-03-06', '惊蛰'),
    ('2027-03-21', '春分'),
    ('2027-04-05', '清明'),
    ('2027-04-20', '谷雨'),
    ('2027-05-06', '立夏'),
    ('2027-05-21', '小满'),
    ('2027-06-06', '芒种'),
    ('2027-06-21', '夏至'),
  ];

  String get upcomingSolarTermHint => st.upcomingSolarTermHint(DateTime.now());

  static List<String> medicationTimes(String raw) => raw
      .split(RegExp(r'[,，、;\s]+'))
      .where((v) => v.isNotEmpty)
      .toSet()
      .toList();

  List<Map<String, dynamic>> get medicationSlots {
    final result = <Map<String, dynamic>>[];
    for (final row in medications) {
      if (row['is_active'] == 0) continue;
      Map<String, dynamic> slots = {};
      try {
        slots =
            jsonDecode(row['taken_slots_json'] ?? '{}') as Map<String, dynamic>;
      } catch (_) {}
      final times = medicationTimes(row['schedule_time'].toString());
      for (final time in times) {
        result.add({
          ...row,
          'schedule_time': time,
          '_times': times,
          '_legacy_day': row['last_taken_date'],
          'last_taken_date': slots[time] ?? row['last_taken_date'],
        });
      }
    }
    return result;
  }

  Future<void> addMedication({
    required String personName,
    required String medName,
    String dosage = '',
    required String scheduleTime,
    String notes = '',
  }) async {
    await _optimisticUpsert('medications', {
      'id': _uuid.v4(),
      'person_name': personName.trim(),
      'med_name': medName.trim(),
      'dosage': dosage.trim(),
      'schedule_time': scheduleTime.trim(),
      'notes': notes.trim(),
      'is_active': 1,
    });
  }

  Future<void> toggleMedicationTakenToday(Map<String, dynamic> med) async {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final already = med['last_taken_date']?.toString() == today;
    final times = med['_times'] as List<String>;
    final slots =
        jsonDecode(med['taken_slots_json'] ?? '{}') as Map<String, dynamic>;
    for (final time in times) {
      slots.putIfAbsent(time, () => med['_legacy_day'] ?? '');
    }
    slots[med['schedule_time']] = already ? '' : today;
    await _optimisticUpsert('medications', {
      'id': med['id'],
      'last_taken_date': times.every((t) => slots[t] == today) ? today : '',
      'taken_slots_json': jsonEncode(slots),
    });
  }

  // ===== v1.6：服药打卡依从性 + 余药续方提醒（离线/降级最小支持） =====

  /// 新增药物（带 v1.6 余药字段）：乐观写入本地并进入 outbox，联网时经通用 medications
  /// 资源 PUT 同步；服务端失败时仅保留在本机缓存，页面会明确提示离线。
  Future<void> addMedicationV16({
    required String personName,
    required String medName,
    String dosage = '',
    required String scheduleTime,
    String notes = '',
    double? stockQty,
    String stockUnit = '',
    double dosePerTake = 1,
    int refillRemindDays = 7,
    bool refillRemind = true,
  }) async {
    await _optimisticUpsert('medications', {
      'id': _uuid.v4(),
      'person_name': personName.trim(),
      'med_name': medName.trim(),
      'dosage': dosage.trim(),
      'schedule_time': scheduleTime.trim(),
      'notes': notes.trim(),
      'is_active': 1,
      'stock_qty': stockQty,
      'stock_unit': stockUnit.trim(),
      'dose_per_take': dosePerTake,
      'refill_remind_days': refillRemindDays,
      'refill_remind': refillRemind ? 1 : 0,
    });
  }

  /// 离线/降级模式下写回旧版打卡字段（taken_slots_json / last_taken_date）。
  /// 服务端不参与时，只有这套旧字段可用于本地计算；联网后首次打卡会由服务端实体化。
  Future<void> updateMedicationLegacyFields(
    String id, {
    required String takenSlotsJson,
    required String lastTakenDate,
  }) async {
    await _optimisticUpsert('medications', {
      'id': id,
      'taken_slots_json': takenSlotsJson,
      'last_taken_date': lastTakenDate,
    });
  }

  /// 离线/降级模式下写回余量（续方补药）。
  Future<void> updateMedicationStock(String id, double stockQty) async {
    await _optimisticUpsert('medications', {'id': id, 'stock_qty': stockQty});
  }

  Future<Map<String, dynamic>?> addPackage({
    required String title,
    String carrier = '',
    required String trackingNo,
    String notes = '',
    String phoneTail = '',
    String pickupCode = '',
    String pickupStation = '',
    PackageService? packageService,
  }) async {
    final id = _uuid.v4();
    final tail = phoneTail.trim();
    final storedTail = tail.length > 4 ? tail.substring(tail.length - 4) : tail;
    final pickup = pickupCode.trim();
    final station = pickupStation.trim();
    await _optimisticUpsert('packages', {
      'id': id,
      'title': title.trim(),
      'carrier': carrier.trim(),
      'tracking_no': trackingNo.trim(),
      'status': 'in_transit',
      'notes': notes.trim(),
      if (storedTail.isNotEmpty) 'phone_tail': storedTail,
      if (pickup.isNotEmpty) 'pickup_code': pickup,
      if (station.isNotEmpty) 'pickup_station': station,
    }, triggerFlush: false);
    // 先确保新增行送达服务端，再触发物流查询（查询结果写回该包裹行）。
    try {
      await flushOutbox(includeFailed: false);
    } catch (e) {
      debugPrint('新增包裹后发送写队列失败：$e');
    }
    Map<String, dynamic>? tracked;
    try {
      if (packageService != null) {
        tracked = await packageService.trackPackage(
          trackingNo: trackingNo.trim(),
          packageId: id,
          phoneTail: storedTail.isEmpty ? null : storedTail,
          mobile: tail.isEmpty ? null : tail,
        );
      } else {
        tracked = await client.trackPackage(
          trackingNo.trim(),
          packageId: id,
          phoneTail: storedTail.isEmpty ? null : storedTail,
          mobile: tail.isEmpty ? null : tail,
        );
      }
    } catch (_) {}
    await syncResource('packages');
    return tracked;
  }

  Future<Map<String, dynamic>> refreshPackageTracking(
    Map<String, dynamic> pkg, {
    PackageService? packageService,
    String? mobileOverride,
  }) async {
    final no = (pkg['tracking_no'] ?? '').toString();
    final rawMobile = (mobileOverride ?? pkg['phone_tail'] ?? '')
        .toString()
        .trim();
    final storedTail = rawMobile.length > 4
        ? rawMobile.substring(rawMobile.length - 4)
        : rawMobile;
    final res = packageService != null
        ? await packageService.trackPackage(
            trackingNo: no,
            packageId: pkg['id']?.toString(),
            phoneTail: storedTail.isEmpty ? null : storedTail,
            mobile: rawMobile.isEmpty ? null : rawMobile,
          )
        : await client.trackPackage(
            no,
            packageId: pkg['id']?.toString(),
            phoneTail: storedTail.isEmpty ? null : storedTail,
            mobile: rawMobile.isEmpty ? null : rawMobile,
          );
    await syncResource('packages');
    return res;
  }

  Future<void> updatePackagePhoneTail(
    Map<String, dynamic> pkg,
    String phoneInput,
  ) async {
    final clean = phoneInput.trim();
    final tail = clean.length > 4 ? clean.substring(clean.length - 4) : clean;
    await _optimisticUpsert('packages', {'id': pkg['id'], 'phone_tail': tail});
  }

  Future<void> updatePackageStatus(
    Map<String, dynamic> pkg,
    String status,
  ) async {
    await _optimisticUpsert('packages', {'id': pkg['id'], 'status': status});
  }

  Future<void> generateMonthlyInsight() async {
    if (!isConfigured || isGeneratingReport) return;
    final gen = _sessionGen;
    final scopeId = accountScopeId;
    isGeneratingReport = true;
    notifyListeners();
    try {
      final memberId = currentMember?['id'];
      final result = await client.generateMonthlyInsight();
      if (gen != _sessionGen || memberId != currentMember?['id']) return;
      latestMonthlyInsight = result;
      if (memberId != null) {
        final prefs = await SharedPreferences.getInstance();
        await ScopedPrefs(
          prefs,
          scopeId,
        ).setString('insight_$memberId', jsonEncode(result));
      }
    } finally {
      isGeneratingReport = false;
      notifyListeners();
    }
  }

  // ===== 1.4.9：家庭厨房（冰箱库存 / 菜谱 / 餐单 / 食材别名） =====

  /// 无 id 时自动补 uuid；返回补全后的行副本，不改调用方传入的 map。
  Map<String, dynamic> _withKitchenId(Map<String, dynamic> item) {
    final row = Map<String, dynamic>.from(item);
    if ((row['id']?.toString() ?? '').isEmpty) row['id'] = _uuid.v4();
    return row;
  }

  /// 新增 / 编辑一条冰箱库存；本地立即乐观 upsert（同 id 合并、新行插入头部）并入 outbox。
  ///
  /// v1.6：支持可选的低库存预警阈值 [minQty]（原调用 `savePantryItem(item)` 不变）；
  /// 未传 [minQty] 时若 item 带 `min_qty` 也会规整为有限正数（缺失/0/负/非法 → 0）。
  Future<void> savePantryItem(Map<String, dynamic> item, {num? minQty}) async {
    final row = _withKitchenId(item);
    final raw = minQty ?? row['min_qty'];
    if (raw != null) row['min_qty'] = normalizeMinQty(raw);
    await _optimisticUpsert('pantry-items', row);
  }

  /// 新增 / 编辑一条菜谱；[ingredients_json] 应为 JSON 字符串（传 List 时自动编码兜底）。
  Future<void> saveRecipe(Map<String, dynamic> item) async {
    final row = _withKitchenId(item);
    if (row['ingredients_json'] is List) {
      row['ingredients_json'] = jsonEncode(row['ingredients_json']);
    }
    await _optimisticUpsert('recipes', row);
  }

  /// 新增 / 编辑一条餐单；本地立即乐观 upsert 并入 outbox。
  Future<void> saveMealPlan(Map<String, dynamic> item) async {
    final row = _withKitchenId(item);
    await _optimisticUpsert('meal-plans', row);
  }

  /// 新增 / 编辑一条食材别名（alias → canonical）；[id] 缺省为新 uuid。
  Future<void> saveIngredientAlias({
    required String alias,
    required String canonical,
    String? id,
  }) async {
    final row = <String, dynamic>{
      'id': (id == null || id.isEmpty) ? _uuid.v4() : id,
      'alias': alias.trim(),
      'canonical': canonical.trim(),
    };
    await _optimisticUpsert('ingredient-aliases', row);
  }

  Future<void> deletePantryItem(String id) => deleteItem('pantry-items', id);

  Future<void> deleteRecipe(String id) => deleteItem('recipes', id);

  Future<void> deleteMealPlan(String id) => deleteItem('meal-plans', id);

  Future<void> deleteIngredientAlias(String id) =>
      deleteItem('ingredient-aliases', id);

  /// 菜谱缺料分析（转发 client；失败向上抛，由页面提示）。
  Future<Map<String, dynamic>> analyzeRecipeMissing(
    String recipeId, {
    bool useAi = true,
  }) => client.analyzeRecipeMissing(recipeId, useAi: useAi);

  /// 把菜谱缺料加入购物清单；成功后刷新购物清单本地缓存，返回服务端结果。
  Future<Map<String, dynamic>> addRecipeMissingToShopping(
    String recipeId, {
    List<Map<String, dynamic>>? items,
    bool useAi = true,
  }) async {
    final res = await client.addMissingToShopping(
      recipeId,
      items: items,
      useAi: useAi,
    );
    shopping = await client.listResource('shopping');
    await _saveCache();
    notifyListeners();
    return res;
  }

  /// 库存批量入库；成功后把服务端返回的已入库行 upsert 到本地列表头部并写缓存。
  Future<Map<String, dynamic>> addPantryItemsBatch(
    List<Map<String, dynamic>> items,
  ) async {
    final res = await client.addPantryBatch(items);
    final addedRows = (res['items'] as List<dynamic>? ?? [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => (e['id']?.toString() ?? '').isNotEmpty)
        .toList();
    if (addedRows.isNotEmpty) {
      final addedIds = addedRows.map((e) => e['id'].toString()).toSet();
      pantryItems.removeWhere((e) => addedIds.contains(e['id']?.toString()));
      pantryItems.insertAll(0, addedRows);
    }
    await _saveCache();
    notifyListeners();
    return res;
  }

  // ===== 1.5.1：周期账 / 账单导入 / 家庭相册 / 专注记录 =====

  static num _numField(dynamic v, String field) {
    if (v is num) return v;
    final parsed = num.tryParse(v?.toString().trim() ?? '');
    if (parsed == null) throw FormatException('$field 不是有效数字');
    return parsed;
  }

  static int _intField(dynamic v, String field) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    final parsed = int.tryParse(v?.toString().trim() ?? '');
    if (parsed == null) throw FormatException('$field 不是有效整数');
    return parsed;
  }

  static int _activeFlag(dynamic v) {
    if (v == null) return 1;
    if (v is bool) return v ? 1 : 0;
    if (v is num) return v == 0 ? 0 : 1;
    final t = v.toString().trim().toLowerCase();
    if (t == '0' || t == 'false' || t == 'no' || t == 'off') return 0;
    return 1;
  }

  static String _dateOnly(dynamic v) {
    if (v is DateTime) {
      final m = v.month.toString().padLeft(2, '0');
      final d = v.day.toString().padLeft(2, '0');
      return '${v.year.toString().padLeft(4, '0')}-$m-$d';
    }
    return v?.toString() ?? '';
  }

  /// 新增 / 编辑周期账规则：字段类型规范化后本地乐观 upsert 并入 outbox。
  Future<void> saveRecurringRule(Map<String, dynamic> rule) async {
    final row = Map<String, dynamic>.from(rule);
    if ((row['id']?.toString() ?? '').isEmpty) row['id'] = _uuid.v4();
    row['owner_id'] = currentMember?['id'] ?? row['owner_id'];
    row['amount'] = _numField(row['amount'], 'amount');
    row['day_of_month'] = _intField(row['day_of_month'], 'day_of_month');
    row['is_active'] = _activeFlag(row['is_active']);
    row['start_date'] = _dateOnly(row['start_date']);
    if (row.containsKey('end_date')) {
      final end = row['end_date'];
      if (end == null || end.toString().trim().isEmpty) {
        row['end_date'] = null;
      } else {
        row['end_date'] = _dateOnly(end);
      }
    }
    await _optimisticUpsert('recurring-rules', row);
  }

  Future<void> deleteRecurringRule(String id) =>
      deleteItem('recurring-rules', id);

  /// 立即生成周期账；成功后刷新交易列表并返回 `{created, skipped}`。
  Future<Map<String, dynamic>> runRecurringNow() async {
    final res = await client.runRecurringNow();
    await syncResource('transactions');
    return res;
  }

  static const String _kOfflineBillImportQueueKey =
      'offline_bill_import_queue_v1';

  /// 本机离线暂存、等待上传到服务器的导入账单条数（按已确认账号分区隔离）。
  int pendingOfflineBillImportCount = 0;

  /// 本机离线账单队列分状态统计（已确认 / 待核对 / 待上传 / 失败 / 旧无归属队列）。
  OfflineBillImportSummary offlineBillImportSummary =
      const OfflineBillImportSummary();

  Future<Map<String, dynamic>>? _offlineBillUploadFuture;

  bool get _hasConfirmedOfflineBillScope =>
      confirmedIdentity != null && accountScopeKey.isNotEmpty;

  String? _offlineBillQueueStorageKey() {
    if (!_hasConfirmedOfflineBillScope) return null;
    return AccountScope.scopedKey(_kOfflineBillImportQueueKey, accountScopeId);
  }

  List<Map<String, dynamic>> _decodeOfflineBillQueue(String? raw) {
    if (raw == null || raw.isEmpty) return <Map<String, dynamic>>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      }
    } catch (_) {}
    return <Map<String, dynamic>>[];
  }

  /// 把旧形态（整份 csv）或新形态（分批追踪）的队列条目统一规范化为子批列表。
  List<Map<String, dynamic>> _normalizeOfflineBillBatches(
    Map<String, dynamic> item,
  ) {
    final rawBatches = item['batches'];
    if (rawBatches is List && rawBatches.isNotEmpty) {
      return rawBatches
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
    final csv = (item['csv'] ?? '').toString();
    if (csv.trim().isEmpty) return <Map<String, dynamic>>[];
    final split = splitImportCsvBatches(csv, batchSize: 800);
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < split.length; i++) {
      final b = split[i];
      out.add(<String, dynamic>{
        'batch_index': i,
        'start_row_offset': b.startRowOffset,
        'row_count': b.dataRowCount,
        'csv': b.csv,
        'status': 'pending',
        'error': null,
        'imported': 0,
        'skipped': 0,
        'dedup_hashes': _extractDedupHashesForCsv(b.csv),
      });
    }
    return out;
  }

  List<String> _extractDedupHashesForCsv(String csv, {String? ownerId}) {
    final owner = ownerId ?? (currentMember?['id']?.toString() ?? _accountMemberId);
    final preview = buildBillImportPreview(csv, previewLimit: 100000);
    final out = <String>[];
    for (final r in preview.previewRows) {
      if (r.neutral) continue;
      final keyPart = r.serial.isNotEmpty
          ? r.serial
          : '${r.occurredAt}|${r.amount.toStringAsFixed(2)}|${r.type}|${r.category}|${r.note}';
      out.add('offline-import:$owner:$keyPart');
    }
    return out;
  }

  OfflineBillImportSummary _computeOfflineBillSummary(
    List<Map<String, dynamic>> queue, {
    required bool hasLegacyUnowned,
  }) {
    var confirmed = 0;
    var needsCheck = 0;
    var pending = 0;
    var failed = 0;
    for (final item in queue) {
      final batches = _normalizeOfflineBillBatches(item);
      if (batches.isEmpty) {
        final n = (item['row_count'] as num?)?.toInt() ?? 0;
        pending += n;
        continue;
      }
      for (final b in batches) {
        final rows = (b['row_count'] as num?)?.toInt() ?? 0;
        final st = (b['status'] ?? 'pending').toString();
        switch (st) {
          case 'confirmed':
            confirmed += rows;
            break;
          case 'needs_check':
            needsCheck += rows;
            break;
          case 'failed':
            failed += rows;
            break;
          default:
            pending += rows;
            break;
        }
      }
    }
    return OfflineBillImportSummary(
      confirmedCount: confirmed,
      needsCheckCount: needsCheck,
      pendingCount: pending,
      failedCount: failed,
      hasLegacyUnowned: hasLegacyUnowned,
    );
  }

  /// 读取本机离线暂存账单条数（按已确认账号分区隔离；身份未知时不读取旧全局队列）。
  Future<int> loadOfflineBillImportCount() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyRaw = prefs.getString(_kOfflineBillImportQueueKey);
      final hasLegacy = legacyRaw != null &&
          legacyRaw.trim().isNotEmpty &&
          legacyRaw.trim() != '[]';
      final storageKey = _offlineBillQueueStorageKey();
      if (storageKey == null) {
        // 身份未知：暂停读取与重放，绝不把旧全局队列划给未确认账号。
        offlineBillImportSummary = OfflineBillImportSummary(
          hasLegacyUnowned: hasLegacy,
        );
        pendingOfflineBillImportCount = 0;
        return 0;
      }
      final list = _decodeOfflineBillQueue(prefs.getString(storageKey));
      final summary = _computeOfflineBillSummary(
        list,
        hasLegacyUnowned: hasLegacy,
      );
      offlineBillImportSummary = summary;
      pendingOfflineBillImportCount = summary.remainingCount;
      return pendingOfflineBillImportCount;
    } catch (_) {
      return pendingOfflineBillImportCount;
    }
  }

  /// 服务器不可达时的本机离线兜底：把已解析账单直接写入本机记账列表并持久化，
  /// 同时按已确认的账号分区把分批后的标准化 CSV 暂存到本地待上传队列。
  Future<({int addedLocal, int skippedLocal})> saveOfflineBillImport({
    required String importCsv,
    required BillImportPreview preview,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final storageKey = _offlineBillQueueStorageKey();
    if (storageKey == null) {
      throw StateError('当前账号身份尚未确认，无法保存离线账单队列，请先完成一次联网登录确认身份');
    }
    final existingQueue = _decodeOfflineBillQueue(prefs.getString(storageKey));
    final ownerId = currentMember?['id']?.toString() ?? _accountMemberId;
    final split = splitImportCsvBatches(importCsv, batchSize: 800);
    final batches = <Map<String, dynamic>>[
      for (var i = 0; i < split.length; i++)
        <String, dynamic>{
          'batch_index': i,
          'start_row_offset': split[i].startRowOffset,
          'row_count': split[i].dataRowCount,
          'csv': split[i].csv,
          'status': 'pending',
          'error': null,
          'imported': 0,
          'skipped': 0,
          'dedup_hashes': _extractDedupHashesForCsv(
            split[i].csv,
            ownerId: ownerId,
          ),
        },
    ];

    existingQueue.add(<String, dynamic>{
      'id': const Uuid().v4(),
      'scope_key': accountScopeKey,
      'owner_id': ownerId,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'row_count': preview.validRows,
      'csv': importCsv,
      'batches': batches,
    });
    await prefs.setString(storageKey, jsonEncode(existingQueue));

    // 解析全量有效行写入本机 transactions（中性交易不计入收支）
    final fullPreview = buildBillImportPreview(importCsv, previewLimit: 100000);
    final existingDedup = <String>{};
    for (final tx in transactions) {
      if (tx['deleted_at'] != null || tx['is_deleted'] == true) continue;
      final d = (tx['dedup_hash'] ?? '').toString().trim();
      if (d.isNotEmpty) existingDedup.add(d);
    }

    final nowIso = DateTime.now().toUtc().toIso8601String();
    var added = 0;
    var skipped = 0;
    for (final r in fullPreview.previewRows) {
      if (r.neutral) continue;
      final keyPart = r.serial.isNotEmpty
          ? r.serial
          : '${r.occurredAt}|${r.amount.toStringAsFixed(2)}|${r.type}|${r.category}|${r.note}';
      final dedup = 'offline-import:$ownerId:$keyPart';
      if (existingDedup.contains(dedup)) {
        skipped += 1;
        continue;
      }
      existingDedup.add(dedup);
      transactions.add(<String, dynamic>{
        'id': 'offline-import-${const Uuid().v4()}',
        'owner_id': ownerId,
        'amount': r.amount,
        'type': r.type,
        'category': r.category.isEmpty ? null : r.category,
        'note': r.note.isEmpty ? null : r.note,
        'source': 'import_offline',
        'dedup_hash': dedup,
        'confirm_status': 'confirmed',
        'occurred_at': r.occurredAt,
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      added += 1;
    }

    transactions.sort(
      (a, b) => (b['occurred_at']?.toString() ?? '').compareTo(
        a['occurred_at']?.toString() ?? '',
      ),
    );
    await loadOfflineBillImportCount();
    await _saveCache(resources: const {'transactions'});
    notifyListeners();
    return (addedLocal: added, skippedLocal: skipped);
  }

  /// 从一批 CSV 中仅提取指定 1-based 行号（2 起为数据行）重建失败子批 CSV。
  static String _rebuildFailedRowsCsv(String batchCsv, Set<int> failedRows) {
    final lines = const LineSplitter().convert(batchCsv);
    if (lines.isEmpty) return '';
    final out = <String>[lines.first];
    for (var i = 1; i < lines.length; i++) {
      final rowNo = i + 1;
      if (failedRows.contains(rowNo)) {
        out.add(lines[i]);
      }
    }
    return out.length <= 1 ? '' : out.join('\n');
  }

  static bool _isDefiniteImportRejection(Object e) {
    if (e is ApiException) {
      final code = e.statusCode;
      return code >= 400 && code < 500 && code != 408 && code != 429;
    }
    return false;
  }

  /// 把当前已确认分区的本机离线导入队列分批上传到服务器。
  ///
  /// - 手动与自动上传共用同一在途任务（防并发重复提交）；
  /// - 每批提交前和回写前复核会话代次与账号分区，切号立即中止；
  /// - 按批次追踪结果：只清已确认行，行级失败保留失败行，结果不明标 `needs_check`；
  /// - [refreshTransactions] 为 false 时由外层统一刷新交易，避免与 `_runSyncAllRounds` 互等。
  Future<Map<String, dynamic>> uploadPendingOfflineBillImports({
    void Function(int doneBatches, int totalBatches)? onProgress,
    bool includeFailed = true,
    bool includeNeedsCheck = true,
    bool refreshTransactions = true,
  }) {
    final inFlight = _offlineBillUploadFuture;
    if (inFlight != null) return inFlight;
    late final Future<Map<String, dynamic>> fut;
    fut = _uploadPendingOfflineBillImportsImpl(
      onProgress: onProgress,
      includeFailed: includeFailed,
      includeNeedsCheck: includeNeedsCheck,
      refreshTransactions: refreshTransactions,
    ).whenComplete(() {
      if (identical(_offlineBillUploadFuture, fut)) {
        _offlineBillUploadFuture = null;
      }
    });
    _offlineBillUploadFuture = fut;
    return fut;
  }

  Future<Map<String, dynamic>> _uploadPendingOfflineBillImportsImpl({
    void Function(int doneBatches, int totalBatches)? onProgress,
    required bool includeFailed,
    required bool includeNeedsCheck,
    required bool refreshTransactions,
  }) async {
    final gen = _sessionGen;
    final scopeKey = accountScopeKey;
    final storageKey = _offlineBillQueueStorageKey();
    if (storageKey == null || !isConfigured) {
      await loadOfflineBillImportCount();
      notifyListeners();
      return <String, dynamic>{
        'imported': 0,
        'skipped': 0,
        'errors': <dynamic>[],
        'needs_refresh_transactions': false,
        'paused_unverified': storageKey == null,
      };
    }

    final prefs = await SharedPreferences.getInstance();
    final queue = _decodeOfflineBillQueue(prefs.getString(storageKey));
    if (queue.isEmpty) {
      await loadOfflineBillImportCount();
      notifyListeners();
      return const <String, dynamic>{
        'imported': 0,
        'skipped': 0,
        'errors': <dynamic>[],
        'needs_refresh_transactions': false,
      };
    }

    // 规范化每个队列条目的子批
    var totalTargetBatches = 0;
    for (final item in queue) {
      final batches = _normalizeOfflineBillBatches(item);
      item['batches'] = batches;
      for (final b in batches) {
        final st = (b['status'] ?? 'pending').toString();
        final shouldRun =
            st == 'pending' ||
            (includeFailed && st == 'failed') ||
            (includeNeedsCheck && st == 'needs_check');
        if (shouldRun) totalTargetBatches++;
      }
    }

    var doneBatches = 0;
    var totalImported = 0;
    var totalSkipped = 0;
    var totalPeCreated = 0;
    var totalPeSkipped = 0;
    var hasPe = false;
    var needsRefresh = false;
    var abortedByNetwork = false;
    Object? lastNetworkError;
    final errors = <dynamic>[];
    final confirmedDedupHashes = <String>{};

    Future<void> persistProgress() async {
      if (gen != _sessionGen || scopeKey != accountScopeKey) return;
      final remainingQueue = <Map<String, dynamic>>[];
      for (final item in queue) {
        final batches = (item['batches'] as List).cast<Map<String, dynamic>>();
        final hasUnconfirmed = batches.any(
          (b) => (b['status'] ?? 'pending').toString() != 'confirmed',
        );
        if (hasUnconfirmed) {
          remainingQueue.add(item);
        }
      }
      if (remainingQueue.isEmpty) {
        await prefs.remove(storageKey);
      } else {
        await prefs.setString(storageKey, jsonEncode(remainingQueue));
      }
      if (confirmedDedupHashes.isNotEmpty) {
        transactions.removeWhere(
          (tx) =>
              (tx['source']?.toString() ?? '') == 'import_offline' &&
              confirmedDedupHashes.contains(
                (tx['dedup_hash'] ?? '').toString().trim(),
              ),
        );
        confirmedDedupHashes.clear();
        await _saveCache(resources: const <String>{'transactions'});
      }
      await loadOfflineBillImportCount();
      notifyListeners();
    }

    for (final item in queue) {
      if (abortedByNetwork) break;
      if (gen != _sessionGen || scopeKey != accountScopeKey) break;
      final itemScope = (item['scope_key'] ?? '').toString().trim();
      if (itemScope.isNotEmpty && itemScope != scopeKey) continue;
      final batches = (item['batches'] as List).cast<Map<String, dynamic>>();
      for (final batch in batches) {
        if (gen != _sessionGen || scopeKey != accountScopeKey) break;
        final st = (batch['status'] ?? 'pending').toString();
        final shouldRun =
            st == 'pending' ||
            (includeFailed && st == 'failed') ||
            (includeNeedsCheck && st == 'needs_check');
        if (!shouldRun) continue;

        final batchCsv = (batch['csv'] ?? '').toString();
        if (batchCsv.trim().isEmpty) {
          batch['status'] = 'confirmed';
          continue;
        }
        doneBatches++;
        onProgress?.call(doneBatches, totalTargetBatches);

        // 待核对（此前回包丢失/超时）：先走只读预检核对服务端是否已全部落库。
        if (st == 'needs_check') {
          try {
            final previewRes = await client.previewTransactionsCsv(batchCsv);
            if (gen != _sessionGen || scopeKey != accountScopeKey) break;
            final summary = previewRes['summary'];
            final importable = summary is Map
                ? (summary['importable'] as num?)?.toInt() ?? 0
                : -1;
            final events = summary is Map
                ? (summary['events'] as num?)?.toInt() ?? 0
                : 0;
            final confirmCnt = summary is Map
                ? (summary['needs_confirmation'] as num?)?.toInt() ?? 0
                : 0;
            final conflictCnt = summary is Map
                ? (summary['conflict'] as num?)?.toInt() ?? 0
                : 0;
            if (importable == 0 &&
                events == 0 &&
                confirmCnt == 0 &&
                conflictCnt == 0) {
              batch['status'] = 'confirmed';
              batch['error'] = null;
              needsRefresh = true;
              final hashes = batch['dedup_hashes'];
              if (hashes is List) {
                confirmedDedupHashes.addAll(hashes.map((e) => e.toString()));
              }
              await persistProgress();
              continue;
            }
          } catch (_) {
            // 预检不可用或关闭时，回退由后续导入接口幂等去重。
          }
        }

        try {
          final res = await client.importTransactionsCsv(batchCsv);
          if (gen != _sessionGen || scopeKey != accountScopeKey) break;
          final imp = (res['imported'] as num?)?.toInt() ?? 0;
          final skp = (res['skipped'] as num?)?.toInt() ?? 0;
          totalImported += imp;
          totalSkipped += skp;
          if (imp > 0) needsRefresh = true;
          final pe = res['payment_events'];
          if (pe is Map) {
            hasPe = true;
            final peCreated = (pe['created'] as num?)?.toInt() ?? 0;
            totalPeCreated += peCreated;
            totalPeSkipped += (pe['skipped'] as num?)?.toInt() ?? 0;
            if (peCreated > 0) needsRefresh = true;
          }
          final rawErrs = res['errors'];
          final batchErrors = rawErrs is List ? rawErrs : const <dynamic>[];
          if (batchErrors.isEmpty) {
            batch['status'] = 'confirmed';
            batch['error'] = null;
            batch['imported'] = ((batch['imported'] as num?)?.toInt() ?? 0) + imp;
            batch['skipped'] = ((batch['skipped'] as num?)?.toInt() ?? 0) + skp;
            final hashes = batch['dedup_hashes'];
            if (hashes is List) {
              confirmedDedupHashes.addAll(hashes.map((e) => e.toString()));
            }
          } else {
            errors.addAll(batchErrors);
            final failedRowNums = <int>{};
            for (final err in batchErrors) {
              if (err is Map) {
                final rn = (err['row'] as num?)?.toInt();
                if (rn != null && rn >= 2) failedRowNums.add(rn);
              }
            }
            final failedCsv = failedRowNums.isEmpty
                ? batchCsv
                : _rebuildFailedRowsCsv(batchCsv, failedRowNums);
            final failedHashes = failedCsv.isEmpty
                ? const <String>[]
                : _extractDedupHashesForCsv(failedCsv);
            final failedHashSet = failedHashes.toSet();
            final origHashes = batch['dedup_hashes'];
            if (origHashes is List) {
              for (final h in origHashes) {
                final hs = h.toString();
                if (!failedHashSet.contains(hs)) {
                  confirmedDedupHashes.add(hs);
                }
              }
            }
            if (failedCsv.isNotEmpty) {
              batch['csv'] = failedCsv;
              batch['row_count'] = failedRowNums.isNotEmpty
                  ? failedRowNums.length
                  : batchErrors.length;
              batch['dedup_hashes'] = failedHashes;
            }
            batch['status'] = 'failed';
            batch['error'] = '有 ${batchErrors.length} 行被服务端拒绝，已保留待处理';
          }
          await persistProgress();
        } catch (e) {
          if (gen != _sessionGen || scopeKey != accountScopeKey) break;
          if (_isDefiniteImportRejection(e)) {
            batch['status'] = 'failed';
            batch['error'] = e.toString();
            errors.add(<String, dynamic>{
              'batch': batch['batch_index'],
              'message': e.toString(),
            });
            await persistProgress();
          } else {
            // 网络/超时/5xx：服务端可能已落库，标记待核对并停止后续批次，不误清。
            batch['status'] = 'needs_check';
            batch['error'] = '提交结果不明，请先查重核对：$e';
            abortedByNetwork = true;
            lastNetworkError = e;
            await persistProgress();
            break;
          }
        }
      }
    }

    if (gen == _sessionGen && scopeKey == accountScopeKey) {
      await persistProgress();
      if (refreshTransactions && needsRefresh && _syncAllFuture == null) {
        try {
          await syncResource('transactions');
        } catch (e) {
          debugPrint('离线账单上传后刷新交易失败：$e');
        }
      }
    }

    if (abortedByNetwork && lastNetworkError != null && includeNeedsCheck) {
      throw lastNetworkError;
    }

    return <String, dynamic>{
      'imported': totalImported,
      'skipped': totalSkipped,
      'errors': errors,
      'needs_refresh_transactions': needsRefresh,
      'confirmed_count': offlineBillImportSummary.confirmedCount,
      'needs_check_count': offlineBillImportSummary.needsCheckCount,
      'pending_count': offlineBillImportSummary.pendingCount,
      'failed_count': offlineBillImportSummary.failedCount,
      if (hasPe)
        'payment_events': <String, dynamic>{
          'created': totalPeCreated,
          'skipped': totalPeSkipped,
        },
    };
  }

  /// v2.5.15：成员级音乐播放器背景配置（来自服务端 member_settings.music_bg_json，换设备同步）。
  MusicBackgroundConfig get musicBackgroundConfig {
    final raw = memberSettings?['music_bg_json']?.toString();
    if (raw != null && raw.trim().isNotEmpty) {
      return MusicBackgroundConfig.fromJsonString(raw);
    }
    return const MusicBackgroundConfig();
  }

  /// 保存成员音乐背景配置并同步至服务端 member_settings（旧服务端自动忽略未知列不报错）。
  Future<void> saveMusicBackgroundConfig(MusicBackgroundConfig config) async {
    final encoded = jsonEncode(config.toJson());
    memberSettings = <String, dynamic>{
      ...?memberSettings,
      'music_bg_json': encoded,
    };
    notifyListeners();
    if (!isConfigured) return;
    try {
      await client.upsertResource('member-settings', <String, dynamic>{
        'music_bg_json': encoded,
      });
    } catch (e) {
      debugPrint('同步音乐背景设置失败：$e');
    }
  }

  /// 上传相册自定义音乐背景图到服务端附件通道，返回持久化路径。
  Future<String> uploadMusicBackgroundImage(
    Uint8List bytes, {
    String mime = 'image/jpeg',
  }) async {
    final res = await client.uploadImage(base64Encode(bytes), mime: mime);
    final url = (res['url'] ?? res['path'] ?? '').toString().trim();
    if (url.isEmpty) {
      throw StateError('服务端未返回图片地址');
    }
    return url;
  }

  /// v2.5.15：服务端疑似重复忽略指纹集合（唯一真源，所有入口共享）。
  final Set<String> ignoredDuplicateFingerprints = <String>{};
  bool _migratedLegacyDupIgnores = false;

  /// v2.5.15：同步服务端疑似重复忽略指纹，并一次性迁移/删除旧本机两套 SharedPreferences 忽略存储。
  Future<void> syncDuplicateIgnores() async {
    if (!isConfigured) return;
    try {
      await _migrateLegacyLocalDuplicateIgnoresOnce();
      final serverFps = await client.getDuplicateIgnores();
      ignoredDuplicateFingerprints
        ..clear()
        ..addAll(serverFps);
      notifyListeners();
    } catch (_) {
      // 忽略拉取失败不影响主同步
    }
  }

  Future<void> _migrateLegacyLocalDuplicateIgnoresOnce() async {
    if (_migratedLegacyDupIgnores) return;
    _migratedLegacyDupIgnores = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyKeys = prefs
          .getKeys()
          .where(
            (k) =>
                k.startsWith('lifeos_ledger_ignored_dup_groups_v1_') ||
                k.startsWith('lifeos_ignored_dup_fp_v1_'),
          )
          .toList(growable: false);
      if (legacyKeys.isEmpty) return;

      final ownerId = currentMember?['id']?.toString() ?? '';
      final txById = <String, Map<String, dynamic>>{};
      for (final raw in transactions) {
        if (raw is Map<String, dynamic>) {
          final id = raw['id']?.toString() ?? '';
          if (id.isNotEmpty) txById[id] = raw;
        }
      }

      final toUpload = <String>{};
      for (final key in legacyKeys) {
        final saved = prefs.getStringList(key) ?? const <String>[];
        for (final entry in saved) {
          if (entry.startsWith('v1|')) {
            toUpload.add(entry);
            continue;
          }
          // 旧记账页组 key：id1|id2|...
          final parts = entry
              .split('|')
              .map((e) => e.trim())
              .where((e) => e.isNotEmpty)
              .toList();
          if (parts.length >= 2) {
            for (final id in parts.skip(1)) {
              final tx = txById[id];
              if (tx != null) {
                toUpload.add(
                  duplicateContentFingerprintOfTx(tx, fallbackOwnerId: ownerId),
                );
              }
            }
            continue;
          }
          // 旧对账页格式：reason|transaction:id|sourceId|title|amt 或 transaction:id
          for (final token in parts) {
            final cleanId = token.startsWith('transaction:')
                ? token.substring('transaction:'.length)
                : token;
            final tx = txById[cleanId];
            if (tx != null) {
              toUpload.add(
                duplicateContentFingerprintOfTx(tx, fallbackOwnerId: ownerId),
              );
            }
          }
        }
      }

      if (toUpload.isNotEmpty) {
        await client.addDuplicateIgnores(toUpload.toList(growable: false));
      }
      // 迁移完成后彻底删除旧本机存储，不留双真源
      for (final key in legacyKeys) {
        await prefs.remove(key);
      }
    } catch (_) {
      _migratedLegacyDupIgnores = false;
    }
  }

  /// v2.5.15：将疑似重复内容指纹持久化写入服务端，并同步更新内存真源。
  Future<void> ignoreDuplicateFingerprints(
    Iterable<String> fingerprints,
  ) async {
    final cleaned = fingerprints
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (cleaned.isEmpty) return;
    ignoredDuplicateFingerprints.addAll(cleaned);
    notifyListeners();
    if (!isConfigured) return;
    try {
      final serverFps = await client.addDuplicateIgnores(cleaned);
      ignoredDuplicateFingerprints.addAll(serverFps);
      notifyListeners();
    } catch (_) {
      // 弱网下先保持会话内已忽略，下次同步时仍由用户重试
    }
  }

  /// v2.5.15：取消疑似重复忽略（恢复提示），以服务端返回的剩余忽略列表为准更新内存真源。
  ///
  /// - 已连接服务端时必须先 DELETE 成功，才移除本地指纹；请求失败会抛出异常且本地状态不变，
  ///   让界面能提示重试并保持当前忽略状态。
  /// - 未配置服务端（离线本机会话）时忽略只存在于内存，直接移除即可撤销。
  Future<void> unignoreDuplicateFingerprints(
    Iterable<String> fingerprints,
  ) async {
    final cleaned = fingerprints
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (cleaned.isEmpty) return;
    if (!isConfigured) {
      ignoredDuplicateFingerprints.removeAll(cleaned);
      notifyListeners();
      return;
    }
    final serverFps = await client.removeDuplicateIgnores(cleaned);
    ignoredDuplicateFingerprints
      ..clear()
      ..addAll(serverFps);
    notifyListeners();
  }

  /// v2.5.15：一次性批量入账历史导入积压的 pending 支付事件（仅金额与方向明确项）。
  Future<Map<String, dynamic>> batchResolveImportPaymentEvents({
    String source = 'csv',
  }) async {
    final res = await client.batchResolvePaymentEvents(source: source);
    await syncResource('transactions');
    return res;
  }

  bool _flushingOfflineBills = false;

  /// v2.5.15：syncAll 恢复连通后自动静默上传离线暂存账单（只上传当前已确认分区的 pending 批次；
  /// 不直接调 syncResource，返回是否需要外层刷新交易，避免与 _runSyncAllRounds 互等）。
  Future<bool> _flushPendingOfflineBillImportsSilently() async {
    if (_flushingOfflineBills || !isConfigured || !_hasConfirmedOfflineBillScope) {
      return false;
    }
    _flushingOfflineBills = true;
    try {
      await loadOfflineBillImportCount();
      if (offlineBillImportSummary.pendingCount <= 0) return false;
      final res = await uploadPendingOfflineBillImports(
        includeFailed: false,
        includeNeedsCheck: false,
        refreshTransactions: false,
      );
      return res['needs_refresh_transactions'] == true;
    } catch (_) {
      // 网络波动或服务端暂不可用时静默保留队列，下次同步自动重试
      return false;
    } finally {
      _flushingOfflineBills = false;
    }
  }

  /// 停止当前账号的离线账单上传队列；[removeLocalPlaceholders] 为 true 时一并移除本机离线占位记录。
  Future<void> clearPendingOfflineBillImports({
    bool removeLocalPlaceholders = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final storageKey = _offlineBillQueueStorageKey();
    if (storageKey != null) {
      await prefs.remove(storageKey);
    }
    if (removeLocalPlaceholders) {
      transactions.removeWhere(
        (tx) => (tx['source']?.toString() ?? '') == 'import_offline',
      );
      await _saveCache(resources: const <String>{'transactions'});
    }
    await loadOfflineBillImportCount();
    notifyListeners();
  }

  /// 导入 CSV 账单；成功后刷新交易列表并返回 `{imported, skipped, errors}`。
  ///
  /// [associations] 为 B1 逐行显式选择（关联候选 / 显式新建 / 跳过），
  /// 行号为本次 CSV 的数据行号；未选择的行不会被自动入账或覆盖。
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) async {
    final res = await client.importTransactionsCsv(
      csv,
      associations: associations,
    );
    await syncResource('transactions');
    return <String, dynamic>{
      ...res,
      'imported': res['imported'] ?? 0,
      'skipped': res['skipped'] ?? 0,
      'errors': res['errors'] ?? <dynamic>[],
    };
  }

  /// B1：账单补导服务端预览（只读，不写库）。
  Future<Map<String, dynamic>> previewTransactionsCsv(String csv) =>
      client.previewTransactionsCsv(csv);

  /// B1：解除支付事件的错误关联；自动生成的交易会被软删，随后刷新交易列表。
  Future<Map<String, dynamic>> unlinkPaymentEvent(String id) async {
    final res = await client.unlinkPaymentEvent(id);
    await syncResource('transactions');
    return res;
  }

  /// B1：取消已忽略的支付事件（回到待核对）。
  Future<Map<String, dynamic>> restorePaymentEvent(String id) =>
      client.restorePaymentEvent(id);

  /// 上传家庭相册照片，返回可访问的 photo_url；上传失败向上抛异常。
  Future<String> uploadFamilyPhoto(
    String base64, {
    String mime = 'image/jpeg',
  }) async {
    final res = await client.uploadPhoto(base64, mime: mime);
    final url = res['url']?.toString() ?? '';
    if (url.isEmpty) {
      throw ApiException(500, '上传失败：响应缺少 url');
    }
    return url;
  }

  /// 新增 / 编辑一张家庭相册照片（id 为空则新建）；本地乐观 upsert 并入 outbox。
  Future<void> saveFamilyPhoto({
    String? id,
    required String photoUrl,
    String? caption,
    String? takenAt,
  }) async {
    final row = <String, dynamic>{
      'id': (id == null || id.isEmpty) ? _uuid.v4() : id,
      'owner_id': currentMember?['id'],
      'photo_url': photoUrl,
      'caption': ?caption,
      if (takenAt != null && takenAt.trim().isNotEmpty) 'taken_at': takenAt,
    };
    await _optimisticUpsert('family-photos', row);
  }

  Future<void> deleteFamilyPhoto(String id) => deleteItem('family-photos', id);

  /// 保存一次已完成的专注记录；起止时间统一存 UTC ISO 字符串。
  Future<void> saveFocusSession({
    String? task,
    required DateTime startedAt,
    required DateTime endedAt,
    required int durationSec,
    String? note,
  }) async {
    final cleanTask = task?.trim() ?? '';
    final cleanNote = note?.trim() ?? '';
    final row = <String, dynamic>{
      'id': _uuid.v4(),
      'owner_id': currentMember?['id'],
      'started_at': startedAt.toUtc().toIso8601String(),
      'ended_at': endedAt.toUtc().toIso8601String(),
      'duration_sec': durationSec,
      if (cleanTask.isNotEmpty) 'task': cleanTask,
      if (cleanNote.isNotEmpty) 'note': cleanNote,
    };
    await _optimisticUpsert('focus-sessions', row);
  }

  /// 新增 / 更新一条交易（1.5.1）：更新时仅合并传入键，传 `'split_json': null` 可清空分摊
  /// （null 保留在 payload 里，服务端写 NULL）；新建（无 id）时自动补 id / source /
  /// confirm_status / occurred_at；owner_id 缺省取当前成员。
  Future<void> saveTransaction(Map<String, dynamic> tx) async {
    final row = Map<String, dynamic>.from(tx);
    final isNew = (row['id']?.toString() ?? '').isEmpty;
    if (isNew) {
      row['id'] = _uuid.v4();
      row['source'] ??= 'manual';
      row['confirm_status'] ??= 'confirmed';
      if ((row['occurred_at']?.toString().trim() ?? '').isEmpty) {
        row.remove('occurred_at');
      }
    }
    if ((row['owner_id']?.toString() ?? '').isEmpty) {
      final me = currentMember?['id']?.toString() ?? '';
      if (me.isNotEmpty) {
        row['owner_id'] = me;
      } else {
        row.remove('owner_id');
      }
    }
    final rawAmount = row['amount'];
    if (rawAmount != null) {
      final amount = _numField(rawAmount, 'amount');
      if (!amount.isFinite || amount <= 0) {
        throw ArgumentError('金额必须大于零');
      }
      row['amount'] = fromCents(toCents(amount.toDouble()));
    }
    // occurred_at：'YYYY-MM-DD' 是自然日，落在当地正午避免时区换算跨天；
    // ISO 字符串 / DateTime 统一转 UTC ISO。空串视为未传（更新时不动原值）。
    final rawOccurred = row['occurred_at'];
    if (rawOccurred == null) {
      // 新建时补当前时间；更新时未传则不动原值，显式传 null 原样透传。
      if (isNew) {
        row['occurred_at'] = DateTime.now().toUtc().toIso8601String();
      }
    } else if (rawOccurred is DateTime) {
      row['occurred_at'] = rawOccurred.toUtc().toIso8601String();
    } else {
      final rawText = rawOccurred.toString().trim();
      if (rawText.isEmpty || rawText == 'null') {
        row.remove('occurred_at');
      } else if (RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(rawText)) {
        final d = DateTime.tryParse(rawText);
        if (d == null || d.toIso8601String().substring(0, 10) != rawText) {
          throw ArgumentError('日期无效');
        }
        row['occurred_at'] = DateTime(
          d.year,
          d.month,
          d.day,
          12,
        ).toUtc().toIso8601String();
      } else {
        final parsed = DateTime.tryParse(rawText);
        if (parsed == null) throw ArgumentError('日期无效');
        row['occurred_at'] = parsed.toUtc().toIso8601String();
      }
    }
    await _optimisticUpsert('transactions', row);
  }

  // ===========================================================================
  // v2.2 P0：本机完整备份（设置 / 草稿 / 队列 / 未同步附件 / 版本清单）
  // ===========================================================================

  /// 设备本机设置白名单中显式导出的 key（非敏感、重装后用于复现体验）。
  static const Set<String> _backupExplicitDevicePrefKeys = <String>{
    'theme_key',
    'dark_mode',
    'font_scale',
    'scene_mode',
    'scene_auto',
    'explicit_role',
    'scene_auto_policy_v1',
    'scene_manual_contexts_v1',
    'scene_switch_notice_v1',
    'region_label',
    'region_province',
    'region_city',
    'region_district',
    'region_province_code',
    'region_city_code',
    'region_district_code',
    'region_lat',
    'region_lng',
    'custom_briefing_topics',
    'custom_briefing_urls',
    'briefing_news_count',
    'show_ai_deals',
    'enable_metrics_tracking',
    'show_admin_family_ledger',
    'term_start_date',
    'quick_expense_templates',
    'blocked_payment_keywords',
    'allow_byok',
    'ai_use_personal_data',
    'ai_web_search',
    'ai_message_feedback',
    'ai_handled_actions',
    'social_insurance_cfg_v1',
    'gpa_goal_v1',
    'announcement_popup_shown_v1',
  };

  /// 设备本机设置白名单前缀（含并发迭代新增的 `elder_` 等分组）。
  static const List<String> _backupDevicePrefPrefixes = <String>[
    'home_',
    'feature_',
    'toggle_',
    'elder_',
    'reminder_',
    'auto_record_',
    'pop_',
    'ai_chat_',
    'ai_conv_',
    'ai_web_search',
    'ai_message_feedback',
    'ai_use_personal_data',
    'ai_handled_actions',
  ];

  /// 密钥/凭证类词元：按 `_` 分词匹配（避免误伤 `blocked_payment_keywords`）。
  static const Set<String> _backupSecretTokens = <String>{
    'key',
    'keys',
    'apikey',
    'secret',
    'token',
    'password',
    'vault',
    'licence',
    'license',
    'invite',
    'credential',
    'credentials',
  };

  /// 任何情况下都不写入备份/不从备份恢复的 key（连接配置由用户重新输入）。
  static const Set<String> _backupNeverExportKeys = <String>{
    'server_url',
    'api_key',
    'admin_key_vault_v1',
  };

  /// 设备本机设置是否可写入本机备份/从备份恢复：白名单 + 排除任何疑似密钥。
  static bool isExportableDevicePref(String key) {
    if (key.isEmpty) return false;
    if (_backupNeverExportKeys.contains(key)) return false;
    // 显式白名单优先（如 theme_key 含 "key" 词元但不是密钥）。
    if (_backupExplicitDevicePrefKeys.contains(key)) return true;
    final lower = key.toLowerCase();
    for (final token in lower.split(RegExp(r'[^a-z0-9]+'))) {
      if (_backupSecretTokens.contains(token)) return false;
    }
    if (lower.contains('vault') ||
        lower.contains('secret') ||
        lower.contains('password') ||
        lower.contains('token') ||
        lower.contains('invite')) {
      return false;
    }
    for (final prefix in _backupDevicePrefPrefixes) {
      if (lower.startsWith(prefix)) return true;
    }
    return false;
  }

  /// 账号分区内的业务数据 key（缓存、游标、发件箱、AI 最近会话等）。
  static bool _isBackupScopedBaseKey(String baseKey) {
    return baseKey.startsWith('cache_') ||
        baseKey.startsWith('insight_') ||
        baseKey.startsWith('ai_last_') ||
        baseKey == 'payment_reviews_cache_v1' ||
        baseKey == 'sync_cursor_v1' ||
        baseKey == 'last_sync_time' ||
        baseKey == 'outbox_v1' ||
        baseKey == 'me_instance' ||
        baseKey == 'sync_batch_unsupported_instance_v1' ||
        baseKey == 'sync_batch_pull_failed_instance_v1';
  }

  bool get _localWritesBusy =>
      isSyncing ||
      outbox.isFlushing ||
      _chatInFlight.isNotEmpty ||
      _chatSendFutures.isNotEmpty;

  /// 等待本机写入（同步 / 发件箱 flush / 聊天发送）静默，最多等 [timeout]。
  /// 返回 true 表示已静默；false 表示超时后仍有在途写入（快照会记录 `in_flight`）。
  Future<bool> waitForLocalQuiescence({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!_localWritesBusy) return true;
    final sw = Stopwatch()..start();
    while (_localWritesBusy && sw.elapsed < timeout) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return !_localWritesBusy;
  }

  static Future<void> _writePrefValue(
    SharedPreferences prefs,
    String key,
    Object? value,
  ) async {
    if (value == null) {
      await prefs.remove(key);
    } else if (value is String) {
      await prefs.setString(key, value);
    } else if (value is bool) {
      await prefs.setBool(key, value);
    } else if (value is int) {
      await prefs.setInt(key, value);
    } else if (value is double) {
      await prefs.setDouble(key, value);
    } else if (value is List) {
      await prefs.setStringList(key, value.map((e) => e.toString()).toList());
    } else {
      await prefs.setString(key, jsonEncode(value));
    }
  }

  static List<OutboxEntry> _parseOutboxJson(String? raw) {
    final out = <OutboxEntry>[];
    if (raw == null || raw.isEmpty) return out;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        for (final item in decoded) {
          final e = OutboxEntry.tryParse(item);
          if (e != null) out.add(e);
        }
      }
    } catch (_) {}
    return out;
  }

  /// 备份内容计数清单（版本清单用，不含任何密钥/正文）。
  Map<String, int> _backupCountsFor({int? chatQueueCount}) => <String, int>{
    'transactions': transactions.length,
    'todos': todos.length,
    'goals': goals.length,
    'inbox': inbox.length,
    'messages': messages.length,
    'trips': trips.length,
    'family_members': familyMembers.length,
    'events': events.length,
    'subscriptions': subscriptions.length,
    'certificates': certificates.length,
    'budgets': budgets.length,
    'assets': assets.length,
    'wishlist': wishlist.length,
    'shopping': shopping.length,
    'chores': chores.length,
    'courses': courses.length,
    'exams': exams.length,
    'metrics': metrics.length,
    'packages': packages.length,
    'recipes': recipes.length,
    'meal_plans': mealPlans.length,
    'pantry_items': pantryItems.length,
    'family_photos': familyPhotos.length,
    'focus_sessions': focusSessions.length,
    'homework': homework.length,
    'shift_templates': shiftTemplates.length,
    'shift_exceptions': shiftExceptions.length,
    'task_handoffs': taskHandoffs.length,
    'trip_participants': tripParticipants.length,
    'trip_memories': tripMemories.length,
    'recurring_rules': recurringRules.length,
    'ingredient_aliases': ingredientAliases.length,
    'medications': medications.length,
    'grades': grades.length,
    'reports': reports.length,
    'outbox_pending': outbox.pendingCount,
    'outbox_failed': outbox.failedCount,
    'chat_queue': chatQueueCount ?? (_chatQueue?.entries.length ?? 0),
  };

  /// 捕获一份一致的本机备份快照（设置、草稿、队列、未同步附件、版本清单）。
  ///
  /// 先等待同步/发送静默（默认最多 10 秒）；若仍忙则仍捕获但记录 `in_flight: true`。
  /// 同步块记录 `data_change_tick / last_sync_time / outbox 计数 / 游标 / 队列数` 与
  /// 指纹：导出后若又有写入，可从这些字段判断备份已过期需重取。
  Future<LocalBackupSnapshot> captureLocalBackupSnapshot({
    Duration quiescenceTimeout = const Duration(seconds: 10),
    int maxMediaBytes = 24 * 1024 * 1024,
  }) async {
    final idle = await waitForLocalQuiescence(timeout: quiescenceTimeout);
    final inFlight = !idle;
    final prefs = await SharedPreferences.getInstance();
    final instanceId = FamilyChatQueue.normalizeInstance(serverUrl);
    final memberId = _chatMemberId();
    final queueKey = FamilyChatQueue.storageKeyFor(instanceId, memberId);
    final draftKey = FamilyChatQueue.draftKeyFor(instanceId, memberId);
    final loadedQueue = _currentChatQueue;
    // 待发队列以落盘内容为准（每次 put/remove 都已持久化）；内存队列仅在落盘为空时兜底。
    List<FamilyChatPending> queueEntries;
    try {
      final q = await FamilyChatQueue.load(instanceId, memberId);
      queueEntries = List<FamilyChatPending>.of(q.entries);
    } catch (_) {
      queueEntries = <FamilyChatPending>[];
    }
    if (queueEntries.isEmpty &&
        loadedQueue != null &&
        loadedQueue.scopeKey == queueKey &&
        loadedQueue.entries.isNotEmpty) {
      queueEntries = List<FamilyChatPending>.of(loadedQueue.entries);
    }

    // ---- 同步快照块：以下读取均为同步操作，中间不再 await ----
    final now = DateTime.now().toUtc();
    final capturedAt = now.toIso8601String();
    final settings = <String, dynamic>{};
    final scoped = <String, dynamic>{};
    final drafts = <String, dynamic>{};
    final scopeId = accountScopeId;
    final scopePrefix = scopeId.isEmpty ? null : 'acct_$scopeId::';
    final draftScopePrefix = '$instanceId|$memberId|';
    for (final key in prefs.getKeys()) {
      // 设备级设置
      if (isExportableDevicePref(key)) {
        final v = prefs.get(key);
        if (v != null) settings[key] = v;
      }
      // 当前账号分区的业务缓存/游标/发件箱
      String? base;
      if (scopePrefix != null) {
        if (key.startsWith(scopePrefix)) {
          base = key.substring(scopePrefix.length);
        }
      } else if (!AccountScope.isScopedKey(key)) {
        base = key;
      }
      if (base != null && _isBackupScopedBaseKey(base)) {
        final v = prefs.get(key);
        if (v != null) scoped[base] = v;
      }
      // 当前实例+成员的聊天草稿
      if (key.startsWith('family_chat_draft_v1_')) {
        var decodedScope = '';
        try {
          decodedScope = utf8.decode(
            base64Url.decode(
              base64Url.normalize(
                key.substring('family_chat_draft_v1_'.length),
              ),
            ),
          );
        } catch (_) {
          decodedScope = '';
        }
        if (key == draftKey || decodedScope.startsWith(draftScopePrefix)) {
          final v = prefs.getString(key);
          if (v != null && v.isNotEmpty) drafts[key] = v;
        }
      }
    }

    final outboxEntries = outbox.entries.map((e) => e.toJson()).toList();
    final outboxCounts = <String, int>{
      'pending': outbox.pendingCount,
      'failed': outbox.failedCount,
      'total': outbox.entries.length,
    };
    final cursorSnapshot = <String, int>{..._syncCursor};
    final tick = dataChangeTick;
    final lastSync = lastSyncTime;
    final queueEntriesJson = queueEntries.map((e) => e.toJson()).toList();
    final counts = _backupCountsFor(chatQueueCount: queueEntries.length);
    final fingerprint = sha256Hex(
      jsonEncode(<String, dynamic>{
        'data_change_tick': tick,
        'last_sync_time': lastSync,
        'outbox': outboxCounts,
        'sync_cursor': cursorSnapshot,
        'chat_queue_count': queueEntriesJson.length,
        'last_error': lastError,
      }),
    );

    // ---- 未同步附件（待发队列引用的本机图片）：base64 内嵌，超限跳过并记录 ----
    final media = <Map<String, dynamic>>[];
    final mediaSkipped = <Map<String, dynamic>>[];
    var mediaBytes = 0;
    final seenPaths = <String>{};
    for (final e in queueEntries) {
      final path = (e.localMediaPath ?? '').trim();
      if (path.isEmpty) continue;
      if (!seenPaths.add(path)) continue;
      try {
        final f = File(path);
        if (!await f.exists()) {
          mediaSkipped.add(<String, dynamic>{
            'path': path,
            'size': 0,
            'reason': 'missing_file',
          });
          continue;
        }
        final size = await f.length();
        if (mediaBytes + size > maxMediaBytes) {
          mediaSkipped.add(<String, dynamic>{
            'path': path,
            'size': size,
            'reason': 'over_cap',
          });
          continue;
        }
        final bytes = await f.readAsBytes();
        if (mediaBytes + bytes.length > maxMediaBytes) {
          mediaSkipped.add(<String, dynamic>{
            'path': path,
            'size': bytes.length,
            'reason': 'over_cap',
          });
          continue;
        }
        mediaBytes += bytes.length;
        final segs = path.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty);
        media.add(<String, dynamic>{
          'path': path,
          'filename': segs.isEmpty ? '' : segs.last,
          'bytes': bytes.length,
          'size': bytes.length,
          'mime':
              e.mediaMime ??
              FamilyChatMediaStore.normalizeMime(null, pathHint: path),
          'attachment_id': e.attachmentId,
          'base64': base64Encode(bytes),
        });
      } catch (_) {
        mediaSkipped.add(<String, dynamic>{
          'path': path,
          'size': 0,
          'reason': 'read_error',
        });
      }
    }

    final member = currentMember;
    final memberIdValue = (member?['id']?.toString().trim() ?? '').isNotEmpty
        ? member!['id'].toString().trim()
        : _accountMemberId;
    final lastSyncTimeSnapshot = lastSync;
    final data = <String, dynamic>{
      'format': kLocalBackupFormat,
      'format_version': kLocalBackupFormatVersion,
      'exported_at': capturedAt,
      'app': <String, dynamic>{'name': 'lifeos_app', 'version': kAppVersion},
      'server': <String, dynamic>{
        'url': AccountScope.normalizeServerUrl(serverUrl),
        'instance': (serverInstance ?? '').trim(),
        'auth_required': true,
        'credentials_included': false,
      },
      'account': <String, dynamic>{
        'member_id': memberIdValue,
        'name': (member?['name'] ?? '').toString(),
        'role': (member?['role'] ?? '').toString(),
        'scope_key': accountScopeKey,
        'scope_id': scopeId,
      },
      'version_manifest': <String, dynamic>{
        'app_version': kAppVersion,
        'backup_format': kLocalBackupFormatVersion,
        'local_db_schema': 2,
        'sync_toggles': SyncToggles.instance.toJson(),
        'sync_cursor': cursorSnapshot,
        'last_sync_time': lastSync,
        'counts': counts,
        'outbox': <String, dynamic>{
          'storage_key': outbox.storageKey,
          'pending': outboxCounts['pending'],
          'failed': outboxCounts['failed'],
          'total': outboxCounts['total'],
        },
        'chat_queue': <String, dynamic>{
          'storage_key': queueKey,
          'count': queueEntriesJson.length,
        },
      },
      'snapshot': <String, dynamic>{
        'in_flight': inFlight,
        'captured_at': capturedAt,
        'data_change_tick': tick,
        'last_sync_time': lastSyncTimeSnapshot,
        'outbox_counts': outboxCounts,
        'sync_cursor': cursorSnapshot,
        'chat_queue_count': queueEntriesJson.length,
        'fingerprint': fingerprint,
      },
      'settings': settings,
      'scoped_prefs': scoped,
      'outbox': outboxEntries,
      'outbox_storage_key': outbox.storageKey,
      'chat_queue': <String, dynamic>{
        'storage_key': queueKey,
        'draft_key': draftKey,
        'instance': instanceId,
        'member_id': memberId,
        'conversation': FamilyChatQueue.conversationId,
        'entries': queueEntriesJson,
      },
      'chat_drafts': drafts,
      'media': media,
      'media_skipped': mediaSkipped,
    };
    return LocalBackupSnapshot(data: data, capturedAt: now, inFlight: inFlight);
  }

  /// 恢复设备级设置并重新载入到 AppState（不含 serverUrl/apiKey/账号业务数据）。
  Future<void> _reloadDeviceSettingsFromPrefs(SharedPreferences prefs) async {
    final regionLabel = prefs.getString('region_label');
    final customProv = prefs.getString('region_province');
    final customCity = prefs.getString('region_city');
    final customDist = prefs.getString('region_district') ?? '';
    final savedLat = _readPrefsDouble(prefs, 'region_lat');
    final savedLng = _readPrefsDouble(prefs, 'region_lng');
    final hasSavedGeo = _validCoord(savedLat, savedLng);
    if (customProv != null && customCity != null && regionLabel != null) {
      region = RegionOption(
        label: regionLabel,
        cityQuery: customCity,
        province: customProv,
        district: customDist,
        provinceCode: prefs.getString('region_province_code') ?? '',
        cityCode: prefs.getString('region_city_code') ?? '',
        districtCode: prefs.getString('region_district_code') ?? '',
        lat: hasSavedGeo ? savedLat : null,
        lng: hasSavedGeo ? savedLng : null,
      );
    } else if (regionLabel != null) {
      region = kChinaRegions.firstWhere(
        (r) => r.label == regionLabel,
        orElse: () => kChinaRegions.first,
      );
    }
    showAiDeals = prefs.getBool('show_ai_deals') ?? showAiDeals;
    enableMetricsTracking =
        prefs.getBool('enable_metrics_tracking') ?? enableMetricsTracking;
    showAdminFamilyLedger =
        prefs.getBool('show_admin_family_ledger') ?? showAdminFamilyLedger;
    themeKey = prefs.getString('theme_key') ?? themeKey;
    darkMode = prefs.getBool('dark_mode') ?? darkMode;
    sceneMode = prefs.getString('scene_mode') ?? sceneMode;
    sceneAuto = prefs.getBool(_kSceneAutoPrefs) ?? sceneAuto;
    explicitRole = prefs.getString(_kExplicitRolePrefs) ?? explicitRole;
    scenePolicy = _decodeScenePolicy(prefs.getString(_kScenePolicyPrefs));
    manualContextScenes = _decodeSceneMap(
      prefs.getString(_kManualContextScenesPrefs),
    );
    sceneSwitchNotice = SceneSwitchNotice.fromJsonString(
      prefs.getString(_kSceneNoticePrefs),
    );
    fontScale = prefs.getDouble('font_scale') ?? fontScale;
    termStartDate = prefs.getString('term_start_date') ?? termStartDate;
    customBriefingTopics =
        _readPrefsStringList(prefs, 'custom_briefing_topics') ??
        customBriefingTopics;
    customBriefingUrls =
        _readPrefsStringList(prefs, 'custom_briefing_urls') ??
        customBriefingUrls;
    briefingNewsCount =
        prefs.getInt('briefing_news_count') ?? briefingNewsCount;
    blockedPaymentKeywords =
        _readPrefsStringList(prefs, _kBlockedPaymentKeywords) ??
        blockedPaymentKeywords;
    final rawTpl = prefs.getString('quick_expense_templates');
    if (rawTpl != null && rawTpl.isNotEmpty) {
      try {
        quickExpenseTemplates = (jsonDecode(rawTpl) as List<dynamic>)
            .cast<Map<String, dynamic>>();
      } catch (_) {}
    }
    _prefsCache = prefs;
    try {
      await SyncToggles.instance.load(prefs);
    } catch (_) {}
    _notifyGlobalUi();
  }

  /// 解析作用域键 `入口|实例|成员`（成员/实例为空时返回空串）。
  static (String base, String instance, String member) _splitScopeKey(
    String scopeKey,
  ) {
    if (scopeKey.isEmpty) return ('', '', '');
    final parts = scopeKey.split('|');
    if (parts.length < 3) return (scopeKey, '', '');
    final member = parts.removeLast();
    final instance = parts.removeLast();
    return (parts.join('|'), instance, member);
  }

  /// 只允许把附件写回本应用受管媒体根目录；`..`/根目录外/相对路径一律返回 null（改为重建路径）。
  static String? _safeBackupMediaPath(String rawPath) {
    final path = rawPath.trim();
    if (path.isEmpty) return null;
    if (path.contains('\u0000')) return null;
    final rawSegs = path.split(RegExp(r'[\\/]'));
    if (rawSegs.any((s) => s == '..' || s == '.')) return null;
    try {
      var root = FamilyChatMediaStore.root.absolute.uri
          .normalizePath()
          .toFilePath();
      var candidate = File(path).absolute.uri.normalizePath().toFilePath();
      String norm(String p) => Platform.isWindows ? p.toLowerCase() : p;
      final sep = Platform.pathSeparator;
      root = root.endsWith(sep)
          ? root.substring(0, root.length - sep.length)
          : root;
      candidate = candidate.endsWith(sep)
          ? candidate.substring(0, candidate.length - sep.length)
          : candidate;
      final rootPrefix = norm('$root$sep');
      if (!norm(candidate).startsWith(rootPrefix)) return null;
      if (norm(candidate) == norm(root)) return null;
      if (candidate.split(RegExp(r'[\\/]')).any((s) => s == '..')) return null;
      return File(path).absolute.uri.normalizePath().toFilePath();
    } catch (_) {
      return null;
    }
  }

  static String _safeBackupMediaFileName(
    String path,
    String? filename,
    String? attachmentId,
    String? mime,
  ) {
    var base = (filename ?? '').trim();
    if (base.isEmpty && path.isNotEmpty) {
      final segs = path
          .split(RegExp(r'[\\/]'))
          .where((s) => s.isNotEmpty)
          .toList();
      if (segs.isNotEmpty) base = segs.last;
    }
    base = base.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    base = base.replaceAll(RegExp(r'^\.+'), '');
    if (base.length > 80) base = base.substring(base.length - 80);
    final ext = FamilyChatMediaStore.extForMime(
      FamilyChatMediaStore.normalizeMime(mime, pathHint: base),
    );
    if (base.isEmpty || base == ext || !base.contains('.')) {
      final id = (attachmentId ?? '').trim().replaceAll(
        RegExp(r'[^A-Za-z0-9_-]'),
        '_',
      );
      base = base.isEmpty || base == ext
          ? '${id.isEmpty ? _uuid.v4() : id}.$ext'
          : '$base.$ext';
    }
    return base;
  }

  static String _normalizeFieldForCompare(Object? v) {
    if (v == null) return '';
    if (v is bool) return v ? '1' : '0';
    if (v is num) {
      if (v is double && v == v.roundToDouble() && v.abs() < 1e15) {
        return v.toInt().toString();
      }
      return v.toString();
    }
    if (v is List || v is Map) return jsonEncode(v);
    return v.toString();
  }

  static bool _looseFieldEquals(Object? a, Object? b) {
    if (a == b) return true;
    if (a is bool && b is num) return (a ? 1 : 0) == b;
    if (b is bool && a is num) return (b ? 1 : 0) == a;
    if (a is num && b is num) return a.toDouble() == b.toDouble();
    if (a is String && b is num) return num.tryParse(a) == b.toDouble();
    if (b is String && a is num) return num.tryParse(b) == a.toDouble();
    if (a is String && b is bool) {
      final t = a.trim().toLowerCase();
      if (t == 'true' || t == '1') return b;
      if (t == 'false' || t == '0') return !b;
    }
    if (b is String && a is bool) {
      final t = b.trim().toLowerCase();
      if (t == 'true' || t == '1') return a;
      if (t == 'false' || t == '0') return !a;
    }
    return false;
  }

  /// outbox upsert payload 与服务端当前行是否等价（只比较 payload 中非空字段）。
  static bool _outboxPayloadMatchesRow(
    Map<String, dynamic> payload,
    Map<String, dynamic> row,
  ) {
    for (final entry in payload.entries) {
      final key = entry.key;
      if (key == 'id' ||
          key == 'updated_at' ||
          key == 'created_at' ||
          key == 'rev' ||
          key == 'change_seq' ||
          key == 'seq') {
        continue;
      }
      final pv = entry.value;
      if (pv == null) continue;
      if (!row.containsKey(key)) return false;
      final sv = row[key];
      if (_normalizeFieldForCompare(pv) == _normalizeFieldForCompare(sv)) {
        continue;
      }
      if (_looseFieldEquals(pv, sv)) continue;
      return false;
    }
    return true;
  }

  /// 聊天队列项与服务端行是否匹配（内容/归属/图片存在性）。
  bool _chatRowMatchesBackupEntry(
    Map<String, dynamic> row,
    FamilyChatPending entry,
  ) {
    if (!_serverRowMatchesEntry(row, entry)) return false;
    final rowImage = (row['image_url'] ?? '').toString().trim();
    if (entry.needsMediaUpload) {
      // 仍在等上传本机图片：服务端无图则不视为已确认（保留待发以免丢图）。
      return rowImage.isNotEmpty;
    }
    final entryImage = (entry.imageUrl ?? '').toString().trim();
    if (entryImage.isNotEmpty != rowImage.isNotEmpty) return false;
    return true;
  }

  /// 恢复本机完整备份（设置、缓存、发件箱、聊天队列、草稿、未同步附件）。
  ///
  /// 语义：
  /// - 正在同步 / 发送队列时拒绝（[StateError]），不破坏在途状态；
  /// - 仅恢复白名单内的非敏感设备设置（永不恢复 server_url/api_key）；
  /// - 当前账号与备份账号一致（或当前尚未确认）才恢复账号业务数据；当前已确认
  ///   账号与备份不同 → 只恢复设置并标记 `accountMismatch`；
  /// - 合并策略：本机较新的 outbox/队列项（同 resource+id / 同消息 id）优先，
  ///   备份独有的项补回；草稿仅在本机为空时恢复；附件只写回应用受管媒体目录，
  ///   越权/`..` 路径重建到当前成员媒体目录；
  /// - 备份实例与当前服务端实例不一致时清掉恢复的同步游标（下次全量重建）；
  /// - 可选与服务器对账（[reconcileWithServer]）并触发一次 syncAll。
  Future<LocalBackupRestoreResult> restoreLocalBackup(
    LocalBackupData backup, {
    bool reconcileWithServer = true,
  }) async {
    if (backup.format != kLocalBackupFormat) {
      throw const FormatException('不是 LifeOS 本机备份数据');
    }
    if (backup.formatVersion < 1 ||
        backup.formatVersion > kLocalBackupFormatVersion) {
      throw FormatException(
        '不支持的备份格式版本：${backup.formatVersion}（当前支持 $kLocalBackupFormatVersion）',
      );
    }
    if (_localWritesBusy) {
      throw StateError('正在同步或发送队列，请稍后再导入备份');
    }
    final prefs = await SharedPreferences.getInstance();

    // 1) 设备级设置
    var settingsCount = 0;
    for (final entry in backup.settings.entries) {
      if (!isExportableDevicePref(entry.key)) continue;
      if (_backupNeverExportKeys.contains(entry.key)) continue;
      await _writePrefValue(prefs, entry.key, entry.value);
      settingsCount++;
    }
    if (settingsCount > 0) {
      await _reloadDeviceSettingsFromPrefs(prefs);
    }

    // 2) 账号作用域匹配
    final currentScopeKey = accountScopeKey;
    final backupScopeKey = backup.scopeKey;
    final (curBase, _, curMember) = _splitScopeKey(currentScopeKey);
    final (bakBase, bakInstance, bakMember) = _splitScopeKey(backupScopeKey);
    // 同账号判定：完整分区键相同，或入口+成员相同（服务端实例变化/迁移视为同账号，
    // 业务数据可导入但同步游标必须清掉，见 cursorKept）。
    final sameAccount =
        currentScopeKey == backupScopeKey ||
        (currentScopeKey.isNotEmpty &&
            backupScopeKey.isNotEmpty &&
            curBase == bakBase &&
            curMember == bakMember);
    final accountMismatch = currentScopeKey.isNotEmpty && !sameAccount;
    if (accountMismatch) {
      notifyListeners();
      return LocalBackupRestoreResult(
        settingsCount: settingsCount,
        scopedPrefsRestored: 0,
        outboxRestored: 0,
        outboxKeptCurrent: 0,
        chatQueueRestored: 0,
        chatQueueKeptCurrent: 0,
        draftsRestored: 0,
        draftsKeptCurrent: 0,
        mediaRestored: 0,
        mediaFailed: 0,
        mediaRewritten: 0,
        mediaSkipped: const <Map<String, dynamic>>[],
        accountMismatch: true,
        appliedToMemory: false,
        cursorKept: false,
        cursorCleared: false,
        deferredOffline: false,
        reconcile: null,
      );
    }

    final targetScopeKey = currentScopeKey.isNotEmpty
        ? currentScopeKey
        : backupScopeKey;
    final targetScopeId = targetScopeKey.isEmpty
        ? ''
        : AccountScope.scopeIdOf(targetScopeKey);
    final canApplyToMemory =
        !outbox.isBoundEmpty &&
        (currentScopeKey.isNotEmpty || backupScopeKey.isEmpty);
    String prefKeyFor(String baseKey) => targetScopeId.isEmpty
        ? baseKey
        : AccountScope.scopedKey(baseKey, targetScopeId);

    final currentInst = (serverInstance ?? '').trim();
    // 游标仅在「同分区且同实例」时沿用；实例不一致/未确认时清掉，下次全量重建。
    final cursorKept =
        currentScopeKey == backupScopeKey && currentInst == bakInstance;
    final cursorCleared = !cursorKept;

    // 3) 分区缓存 / 游标 / 偏好
    var scopedRestored = 0;
    for (final entry in backup.scopedPrefs.entries) {
      final base = entry.key;
      if (!_isBackupScopedBaseKey(base)) continue;
      if (base == 'outbox_v1') continue; // 结构化 outbox 字段合并
      if (base == 'sync_cursor_v1') {
        if (!cursorKept) continue;
      }
      await _writePrefValue(prefs, prefKeyFor(base), entry.value);
      scopedRestored++;
    }
    if (!cursorKept) {
      // 跨实例/未确认恢复：清掉恢复分区中的同步游标，避免复用旧服务端水位。
      await prefs.remove(prefKeyFor('sync_cursor_v1'));
    }

    // 4) 未同步附件（聊天待发队列引用的本机图片）
    final targetMediaInstance = FamilyChatQueue.normalizeInstance(serverUrl);
    final targetMediaMember = chatMemberId;
    final mediaPathMap = <String, String>{};
    final mediaSkipped = <Map<String, dynamic>>[];
    var mediaRestored = 0;
    var mediaFailed = 0;
    var mediaRewritten = 0;
    var restoredMediaBytes = 0;
    const restoreMediaCap = 24 * 1024 * 1024;
    for (final raw in backup.media) {
      final origPath = (raw['path'] ?? '').toString();
      final b64 = raw['base64'];
      if (b64 is! String || b64.isEmpty) {
        mediaSkipped.add(<String, dynamic>{
          'path': origPath,
          'reason': 'empty',
        });
        continue;
      }
      List<int> bytes;
      try {
        bytes = base64Decode(b64);
      } catch (_) {
        mediaFailed++;
        mediaSkipped.add(<String, dynamic>{
          'path': origPath,
          'reason': 'invalid_base64',
        });
        continue;
      }
      if (bytes.isEmpty) {
        mediaFailed++;
        mediaSkipped.add(<String, dynamic>{
          'path': origPath,
          'reason': 'empty',
        });
        continue;
      }
      if (restoredMediaBytes + bytes.length > restoreMediaCap) {
        mediaSkipped.add(<String, dynamic>{
          'path': origPath,
          'bytes': bytes.length,
          'reason': 'over_cap',
        });
        continue;
      }
      final safePath = _safeBackupMediaPath(origPath);
      String targetPath;
      if (safePath != null) {
        targetPath = safePath;
      } else {
        final fileName = _safeBackupMediaFileName(
          origPath,
          raw['filename']?.toString(),
          raw['attachment_id']?.toString(),
          raw['mime']?.toString(),
        );
        final dir = FamilyChatMediaStore.memberDir(
          instanceId: targetMediaInstance,
          memberId: targetMediaMember,
        );
        targetPath = '${dir.path}${Platform.pathSeparator}$fileName';
        if (origPath.isNotEmpty) mediaRewritten++;
      }
      try {
        final f = File(targetPath);
        if (!await f.parent.exists()) {
          await f.parent.create(recursive: true);
        }
        await f.writeAsBytes(bytes, flush: true);
        if (origPath.isNotEmpty) mediaPathMap[origPath] = targetPath;
        restoredMediaBytes += bytes.length;
        mediaRestored++;
      } catch (_) {
        mediaFailed++;
        mediaSkipped.add(<String, dynamic>{
          'path': origPath,
          'reason': 'write_error',
        });
      }
    }

    // 5) 发件箱合并（本机同 resource+id 优先，备份独有补回）
    final targetOutboxKey = targetScopeId.isEmpty
        ? kOutboxPrefsKey
        : AccountScope.scopedKey(kOutboxPrefsKey, targetScopeId);
    final useMemoryOutbox =
        canApplyToMemory && outbox.storageKey == targetOutboxKey;
    final currentOutbox = useMemoryOutbox
        ? outbox.entries.map((e) => e.copy()).toList()
        : _parseOutboxJson(prefs.getString(targetOutboxKey));
    final outboxKeys = currentOutbox
        .map((e) => '${e.resource}|${e.id}')
        .toSet();
    var outboxRestoredCount = 0;
    var outboxKeptCount = 0;
    final mergedOutbox = <OutboxEntry>[...currentOutbox];
    for (final raw in backup.outbox) {
      final e = OutboxEntry.tryParse(raw);
      if (e == null) continue;
      final k = '${e.resource}|${e.id}';
      if (!outboxKeys.add(k)) {
        outboxKeptCount++;
        continue;
      }
      mergedOutbox.add(e);
      outboxRestoredCount++;
    }
    if (backup.outbox.isNotEmpty) {
      await prefs.setString(
        targetOutboxKey,
        jsonEncode(mergedOutbox.map((e) => e.toJson()).toList()),
      );
      if (canApplyToMemory) {
        outbox.attach(prefs, storageKey: targetOutboxKey);
      }
    }

    // 6) 聊天队列合并（按 id，本机优先；备份独有 pending/failed 补回）
    final backupQueue = backup.chatQueue;
    final backupQueueInstanceRaw = (backupQueue['instance'] ?? backup.serverUrl)
        .toString();
    final backupQueueInstance = FamilyChatQueue.normalizeInstance(
      backupQueueInstanceRaw.isNotEmpty ? backupQueueInstanceRaw : serverUrl,
    );
    final backupRawMember = (backupQueue['member_id'] ?? backup.memberId)
        .toString()
        .trim();
    final backupQueueMember = backupRawMember.isNotEmpty
        ? backupRawMember
        : backup.memberId.trim();
    String targetQueueKey;
    String targetDraftKey;
    if (currentScopeKey.isNotEmpty) {
      targetQueueKey = FamilyChatQueue.storageKeyFor(
        chatInstanceId,
        chatMemberId,
      );
      targetDraftKey = FamilyChatQueue.draftKeyFor(
        chatInstanceId,
        chatMemberId,
      );
    } else {
      final inst = backupQueueInstance.isNotEmpty
          ? backupQueueInstance
          : chatInstanceId;
      final mem = backupQueueMember.isNotEmpty
          ? backupQueueMember
          : chatMemberId;
      targetQueueKey = FamilyChatQueue.storageKeyFor(inst, mem);
      targetDraftKey = FamilyChatQueue.draftKeyFor(inst, mem);
    }
    List<FamilyChatPending> readQueueEntries(String key) {
      final out = <FamilyChatPending>[];
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return out;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final seen = <String>{};
          for (final item in decoded) {
            var e = FamilyChatPending.fromJson(item);
            if (e == null || !seen.add(e.id)) continue;
            if (e.status == FamilyChatStatus.uploading) {
              e = e.copyWith(status: FamilyChatStatus.pending);
            }
            if (e.status == FamilyChatStatus.sent) continue;
            out.add(e);
          }
        }
      } catch (_) {}
      return out;
    }

    final currentQueueEntries = readQueueEntries(targetQueueKey);
    final queueIds = currentQueueEntries.map((e) => e.id).toSet();
    var chatQueueRestoredCount = 0;
    var chatQueueKeptCount = 0;
    final mergedQueue = <FamilyChatPending>[...currentQueueEntries];
    final rawBackupEntries = backupQueue['entries'];
    var backupHadQueueEntries = false;
    if (rawBackupEntries is List) {
      for (final raw in rawBackupEntries) {
        var e = FamilyChatPending.fromJson(raw);
        if (e == null) continue;
        backupHadQueueEntries = true;
        if (!queueIds.add(e.id)) {
          chatQueueKeptCount++;
          continue;
        }
        if (e.status == FamilyChatStatus.uploading) {
          e = e.copyWith(status: FamilyChatStatus.pending);
        }
        if (e.status == FamilyChatStatus.sent) continue;
        final oldPath = e.localMediaPath;
        if (oldPath != null && oldPath.isNotEmpty) {
          final mapped = mediaPathMap[oldPath];
          if (mapped != null) {
            e = e.copyWith(localMediaPath: mapped);
          } else if (_safeBackupMediaPath(oldPath) == null) {
            // 未随备份带入且不在当前受管目录：清空本机路径，保留内容/附件 ID。
            e = e.copyWith(localMediaPath: '');
          }
        }
        mergedQueue.add(e);
        chatQueueRestoredCount++;
      }
    }
    if (backupHadQueueEntries) {
      await prefs.setString(
        targetQueueKey,
        jsonEncode(mergedQueue.map((e) => e.toJson()).toList()),
      );
    }

    // 7) 聊天草稿（仅本机为空/缺失时恢复）
    var draftsRestoredCount = 0;
    var draftsKeptCount = 0;
    final backupDraftKey = FamilyChatQueue.draftKeyFor(
      backupQueueInstance.isNotEmpty ? backupQueueInstance : chatInstanceId,
      backupQueueMember.isNotEmpty ? backupQueueMember : chatMemberId,
    );
    for (final entry in backup.chatDrafts.entries) {
      final key = entry.key;
      final text = entry.value;
      if (!key.startsWith('family_chat_draft_v1_')) continue;
      if (text.trim().isEmpty) continue;
      bool isCurrentScoped = false;
      bool isBackupScoped = false;
      try {
        final decodedScope = utf8.decode(
          base64Url.decode(
            base64Url.normalize(key.substring('family_chat_draft_v1_'.length)),
          ),
        );
        isCurrentScoped = decodedScope.startsWith(
          '${FamilyChatQueue.normalizeInstance(serverUrl)}|$chatMemberId|',
        );
        if (backupQueueInstance.isNotEmpty && backupQueueMember.isNotEmpty) {
          isBackupScoped = decodedScope.startsWith(
            '$backupQueueInstance|$backupQueueMember|',
          );
        }
      } catch (_) {}
      if (!isCurrentScoped && !isBackupScoped && key != backupDraftKey) {
        continue;
      }
      final writeKey = isCurrentScoped ? key : targetDraftKey;
      final currentDraft = prefs.getString(writeKey);
      if (currentDraft != null && currentDraft.trim().isNotEmpty) {
        draftsKeptCount++;
        continue;
      }
      await prefs.setString(writeKey, text);
      draftsRestoredCount++;
    }

    // 8) 应用到内存（仅当前分区与恢复目标一致时）
    var appliedToMemory = false;
    if (canApplyToMemory) {
      appliedToMemory = true;
      final scoped = _prefsFor(prefs);
      lastSyncTime = scoped.getString('last_sync_time');
      _loadSyncCursor(prefs);
      _loadBatchUnsupported(prefs);
      _loadCache(prefs);
      final cachedId = scoped.getString('cache_member_id');
      if (cachedId != null && cachedId.isNotEmpty) {
        latestMonthlyInsight = _decodeJsonMap(
          scoped.getString('insight_$cachedId'),
        );
      }
      _chatQueue = null;
      _chatQueueScope = '';
      try {
        await _ensureChatQueue();
      } catch (e) {
        debugPrint('恢复聊天待发队列失败：$e');
      }
      notifyListeners();
    }

    // 9) 对账与补发
    LocalBackupReconcileResult? reconcile;
    if (reconcileWithServer) {
      if (isConfigured &&
          accountScopeKey.isEmpty &&
          backupScopeKey.isNotEmpty) {
        // 尚未确认身份：先同步确认归属。暂存恢复的发件箱，避免确认后首轮
        // 直接补发未经对账的条目（已确认的不重发、冲突的不覆盖）。
        final pendingKey = targetOutboxKey;
        final parked = prefs.getString(pendingKey);
        final hasParked = parked != null && parked.isNotEmpty && parked != '[]';
        if (hasParked) {
          await prefs.setString(pendingKey, '[]');
        }
        try {
          await syncAll();
        } catch (e) {
          debugPrint('导入后确认身份同步失败：$e');
        }
        if (hasParked) {
          if (accountScopeKey == backupScopeKey) {
            final loaded = _parseOutboxJson(prefs.getString(pendingKey));
            final loadedKeys = loaded
                .map((e) => '${e.resource}|${e.id}')
                .toSet();
            final merged = <OutboxEntry>[...loaded];
            for (final e in _parseOutboxJson(parked)) {
              if (loadedKeys.add('${e.resource}|${e.id}')) merged.add(e);
            }
            await prefs.setString(
              pendingKey,
              jsonEncode(merged.map((e) => e.toJson()).toList()),
            );
            outbox.attach(prefs, storageKey: pendingKey);
          } else {
            await prefs.setString(pendingKey, parked);
          }
        }
      }
      reconcile = await reconcileRestoredQueues();
      if (!reconcile.deferredOffline && !reconcile.dryRun && isConfigured) {
        String? syncError;
        var syncRan = false;
        try {
          syncRan = true;
          await syncAll();
          syncError = lastError;
        } catch (e) {
          syncError = e.toString();
        }
        try {
          await flushOutbox(includeFailed: false);
        } catch (_) {}
        try {
          flushPendingChatMessages();
        } catch (_) {}
        reconcile = reconcile.copyWith(syncRan: syncRan, syncError: syncError);
      }
    }

    return LocalBackupRestoreResult(
      settingsCount: settingsCount,
      scopedPrefsRestored: scopedRestored,
      outboxRestored: outboxRestoredCount,
      outboxKeptCurrent: outboxKeptCount,
      chatQueueRestored: chatQueueRestoredCount,
      chatQueueKeptCurrent: chatQueueKeptCount,
      draftsRestored: draftsRestoredCount,
      draftsKeptCurrent: draftsKeptCount,
      mediaRestored: mediaRestored,
      mediaFailed: mediaFailed,
      mediaRewritten: mediaRewritten,
      mediaSkipped: mediaSkipped,
      accountMismatch: false,
      appliedToMemory: appliedToMemory,
      cursorKept: cursorKept,
      cursorCleared: cursorCleared,
      deferredOffline: reconcile?.deferredOffline ?? false,
      reconcile: reconcile,
    );
  }

  /// 恢复后与服务器对账（不重发已确认项、不覆盖冲突项、缺行项保留待补发）。
  ///
  /// - 离线或尚未确认分区：返回 `deferredOffline: true`，队列原样保留；
  /// - 发件箱：`GET /api/:resource/:id`。upsert 行已存在且 payload 字段一致 → 出队
  ///   （不 PUT）；行缺失/已删 → 保留待补发；行存在但内容不同 → 标 failed 冲突
  ///   （不自动覆盖）；delete 行 404/已删 → 出队（不 DELETE）；仍活跃 → 保留待删；
  /// - 聊天队列：`GET /api/messages/:id`。内容/归属/图片匹配 → 移除（不重发）；
  ///   404 → 保留待补发；存在但不同 → 标 failed/rejected（不自动重发）；
  /// - [dryRun] 为 true 时只统计不写回。
  Future<LocalBackupReconcileResult> reconcileRestoredQueues({
    bool dryRun = false,
  }) async {
    if (!isConfigured || accountScopeKey.isEmpty) {
      return LocalBackupReconcileResult(
        outboxQueued: outbox.pendingCount + outbox.failedCount,
        chatQueued: _currentChatQueue?.entries.length ?? 0,
        deferredOffline: true,
        dryRun: dryRun,
      );
    }
    final api = client;
    final gen = _sessionGen;
    var outboxConfirmed = 0;
    var outboxQueued = 0;
    var outboxConflicts = 0;
    var outboxErrors = 0;
    final removeOutbox = <OutboxEntry>[];
    final updateOutbox = <OutboxEntry>[];
    for (final entry in List<OutboxEntry>.of(outbox.entries)) {
      if (gen != _sessionGen) break;
      try {
        final row = await api.getResourceRow(entry.resource, entry.id);
        if (gen != _sessionGen) break;
        if (entry.isDelete) {
          final alreadyGone = row == null || _isDeletedLocalRow(row);
          if (alreadyGone) {
            removeOutbox.add(entry);
            outboxConfirmed++;
          } else {
            outboxQueued++;
          }
          continue;
        }
        if (row == null || _isDeletedLocalRow(row)) {
          outboxQueued++;
          continue;
        }
        if (_outboxPayloadMatchesRow(entry.payload, row)) {
          removeOutbox.add(entry);
          outboxConfirmed++;
        } else {
          if (!dryRun) {
            entry.status = OutboxEntry.statusFailed;
            entry.lastError = '导入对账：服务端已有不同版本';
          }
          updateOutbox.add(entry);
          outboxConflicts++;
        }
      } catch (e) {
        outboxQueued++;
        outboxErrors++;
        debugPrint('导入对账：读取 ${entry.resource}/${entry.id} 失败：$e');
      }
    }

    final q = await _ensureChatQueue();
    var chatConfirmed = 0;
    var chatQueued = 0;
    var chatConflicts = 0;
    var chatErrors = 0;
    final chatRemove = <String>[];
    final chatFail = <FamilyChatPending>[];
    for (final e in List<FamilyChatPending>.of(q.entries)) {
      if (gen != _sessionGen) break;
      final retryable =
          e.status == FamilyChatStatus.pending ||
          e.status == FamilyChatStatus.unknown ||
          (e.status == FamilyChatStatus.failed && !e.rejected);
      if (!retryable) {
        chatQueued++;
        continue;
      }
      try {
        final row = await api.getResourceRow('messages', e.id);
        if (gen != _sessionGen) break;
        if (row == null) {
          chatQueued++;
          continue;
        }
        if (_chatRowMatchesBackupEntry(row, e)) {
          chatRemove.add(e.id);
          chatConfirmed++;
        } else {
          if (!dryRun) {
            chatFail.add(
              e.copyWith(
                status: FamilyChatStatus.failed,
                lastError: '导入对账：服务端已有不同版本',
                rejected: true,
              ),
            );
          }
          chatConflicts++;
        }
      } catch (err) {
        chatQueued++;
        chatErrors++;
        debugPrint('导入对账：读取消息 ${e.id} 失败：$err');
      }
    }

    if (!dryRun) {
      if ((removeOutbox.isNotEmpty || updateOutbox.isNotEmpty) &&
          !outbox.isBoundEmpty) {
        final remaining = outbox.entries
            .where((e) => !removeOutbox.contains(e))
            .toList();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          outbox.storageKey,
          jsonEncode(remaining.map((e) => e.toJson()).toList()),
        );
        outbox.attach(prefs, storageKey: outbox.storageKey);
      }
      for (final id in chatRemove) {
        await q.remove(id);
        _localSendOrder.remove(id);
      }
      for (final e in chatFail) {
        await q.put(e);
      }
      if (chatRemove.isNotEmpty || chatFail.isNotEmpty) {
        _syncLocalRowsFromQueue(q);
        _sortMessagesForDisplay();
        notifyListeners();
      }
    }

    return LocalBackupReconcileResult(
      outboxConfirmedSkipped: outboxConfirmed,
      outboxQueued: outboxQueued,
      outboxConflicts: outboxConflicts,
      outboxErrors: outboxErrors,
      chatConfirmedSkipped: chatConfirmed,
      chatQueued: chatQueued,
      chatConflicts: chatConflicts,
      chatErrors: chatErrors,
      deferredOffline: false,
      dryRun: dryRun,
    );
  }
}

/// 离线账单导入队列分状态统计（§2.2 T21）。
class OfflineBillImportSummary {
  const OfflineBillImportSummary({
    this.confirmedCount = 0,
    this.needsCheckCount = 0,
    this.pendingCount = 0,
    this.failedCount = 0,
    this.hasLegacyUnowned = false,
  });

  final int confirmedCount;
  final int needsCheckCount;
  final int pendingCount;
  final int failedCount;
  final bool hasLegacyUnowned;

  int get remainingCount => needsCheckCount + pendingCount + failedCount;
  bool get hasAny => remainingCount > 0 || hasLegacyUnowned;
}

/// 同行写操作（确认/拒绝邀请、隐藏名字、退出同行）的结果，供界面给出明确提示。
class TripParticipantWriteResult {
  const TripParticipantWriteResult({
    required this.ok,
    this.queued = false,
    this.rolledBack = false,
    this.conflicted = false,
    this.message,
  });

  /// 服务端已接受（本地乐观值即最终值）。
  final bool ok;

  /// 未配置服务器或网络失败：乐观值已生效并留在 outbox，联网后自动补发。
  final bool queued;

  /// 服务端明确拒绝（4xx）：本地乐观值已回滚为操作前的快照。
  final bool rolledBack;

  /// 409 冲突：服务端上的同行状态已被他人改动，本地已刷新为服务端最新行。
  final bool conflicted;

  final String? message;
}
