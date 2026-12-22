// LifeOS v2.0 · Android 桌面小组件（4×2「LifeOS 今日」）数据侧。
//
// 职责：
//  1. 从 AppState（或旧 SharedPreferences 缓存）构建小组件快照 —— 复用首页
//     `HomeDashboardData.fromState` 的纯函数计算，不依赖 BuildContext；
//  2. 通过 `home_widget` 把快照写入 Android 共享存储并触发桌面刷新；
//  3. 提供小组件点击深链的解析（记一笔 / 拍一拍）与后台刷新注册。
//
// 所有平台调用都走可注入的 [WidgetBridge]，单元测试用 fake 即可，不依赖
// 真实 MethodChannel；真实平台不可用时 [WidgetService.syncFromState] 返回
// `ok:false` 并优雅降级（不抛异常、不影响 App 主流程）。
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:home_widget/home_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/home_dashboard_model.dart';
import 'app_state.dart';

/// 桌面小组件最多展示的安排条数（4×2 只放得下两行）。
const int kWidgetMaxSchedules = 2;

/// 时间标签最大字符数（Unicode 码点）。
const int kWidgetMaxTimeRunes = 11;

/// 标题最大字符数（Unicode 码点），超出部分以「…」截断。
const int kWidgetMaxTitleRunes = 14;

/// 桌面小组件深链（原生 PendingIntent → HomeWidgetLaunchIntent → Flutter）。
class WidgetDeepLinks {
  const WidgetDeepLinks._();

  static const String scheme = 'lifeos';
  static const String addTransaction = 'lifeos://add_transaction';
  static const String universalScan = 'lifeos://universal_scan';
  static const String pendingReview = 'lifeos://pending_review';
}

/// `home_widget` 保存到 Android `HomeWidgetPreferences` 的 key 常量。
///
/// 原生 `LifeOsWidgetProvider.kt` 必须与这里逐字一致。
class WidgetKeys {
  const WidgetKeys._();

  static const String hasData = 'lifeos_widget_has_data';
  static const String scheduleCount = 'lifeos_widget_schedule_count';
  static const String schedule1Time = 'lifeos_widget_schedule_1_time';
  static const String schedule1Title = 'lifeos_widget_schedule_1_title';
  static const String schedule2Time = 'lifeos_widget_schedule_2_time';
  static const String schedule2Title = 'lifeos_widget_schedule_2_title';
  static const String budgetAvailable = 'lifeos_widget_budget_available';
  static const String budgetRemaining = 'lifeos_widget_budget_remaining';
  static const String budgetTotal = 'lifeos_widget_budget_total';
  static const String budgetProgress = 'lifeos_widget_budget_progress';
  static const String budgetUsedPercent = 'lifeos_widget_budget_used_percent';
  static const String budgetOver = 'lifeos_widget_budget_over';
  static const String reconcileBadge = 'lifeos_widget_reconcile_badge';
  static const String reconcileText = 'lifeos_widget_reconcile_text';
  static const String updatedAt = 'lifeos_widget_updated_at';
  static const String updatedAtLabel = 'lifeos_widget_updated_at_label';

  /// 当前成员 id：后台 isolate 重建快照时用它按 owner_id 过滤预算/待核对。
  static const String ownerId = 'lifeos_widget_owner_id';
}

/// 小组件点击后的目标动作。
enum WidgetLaunchAction { none, addTransaction, universalScan, openReconcile }

/// 小组件快照中的一条安排（时间 + 标题）。
@immutable
class WidgetScheduleItem {
  const WidgetScheduleItem({required this.time, required this.title});

  final String time;
  final String title;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WidgetScheduleItem && other.time == time && other.title == title;

  @override
  int get hashCode => Object.hash(time, title);

  @override
  String toString() => 'WidgetScheduleItem($time, $title)';
}

/// 本月预算进度。[usedRatio] 夹在 0..1；[usedPercent] 可超过 100（超支）。
@immutable
class WidgetBudgetProgress {
  const WidgetBudgetProgress({
    required this.hasBudget,
    required this.remaining,
    required this.total,
    required this.usedRatio,
    required this.usedPercent,
    required this.overBudget,
  });

  const WidgetBudgetProgress.none()
    : hasBudget = false,
      remaining = 0,
      total = 0,
      usedRatio = 0,
      usedPercent = 0,
      overBudget = false;

  factory WidgetBudgetProgress.fromDashboard(HomeDashboardData data) {
    if (!data.hasBudget) return const WidgetBudgetProgress.none();
    final total = data.monthBudget;
    final ratio = data.budgetUsedRatio.isFinite
        ? data.budgetUsedRatio.clamp(0.0, 1.0).toDouble()
        : 0.0;
    final percent = data.budgetUsedPercent;
    return WidgetBudgetProgress(
      hasBudget: true,
      remaining: data.budgetRemaining,
      total: total,
      usedRatio: ratio,
      usedPercent: percent < 0 ? 0 : percent,
      overBudget: data.budgetOver,
    );
  }

  final bool hasBudget;

  /// 本月预算剩余（= 总预算 - 本月已用；超支时为负）。
  final double remaining;

  /// 本月总预算。
  final double total;

  /// 已用比例 0..1（用于进度条）。
  final double usedRatio;

  /// 已用百分比整数（可超过 100，表示超支）。
  final int usedPercent;

  /// 是否已超支。
  final bool overBudget;

  /// 进度条进度 0..100。
  int get progressPercent => (usedRatio * 100).round().clamp(0, 100);

  /// 剩余金额文本，如 `¥2,900.00`；未设预算时为空串。
  String get remainingText => hasBudget ? formatHomeYuan(remaining) : '';

  /// 总预算文本，如 `¥3,000.00`；未设预算时为空串。
  String get totalText => hasBudget ? formatHomeYuan(total) : '';

  /// 百分比文本，如 `3%`；未设预算时为空串。
  String get percentText => hasBudget ? '$usedPercent%' : '';

  Map<String, Object> toWidgetData() => <String, Object>{
    WidgetKeys.budgetAvailable: hasBudget,
    WidgetKeys.budgetRemaining: remainingText,
    WidgetKeys.budgetTotal: totalText,
    WidgetKeys.budgetProgress: progressPercent,
    WidgetKeys.budgetUsedPercent: usedPercent,
    WidgetKeys.budgetOver: overBudget,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WidgetBudgetProgress &&
          other.hasBudget == hasBudget &&
          other.remaining == remaining &&
          other.total == total &&
          other.usedRatio == usedRatio &&
          other.usedPercent == usedPercent &&
          other.overBudget == overBudget;

  @override
  int get hashCode =>
      Object.hash(hasBudget, remaining, total, usedRatio, usedPercent, overBudget);

  @override
  String toString() =>
      'WidgetBudgetProgress(hasBudget: $hasBudget, remaining: $remaining, '
      'total: $total, usedRatio: $usedRatio, usedPercent: $usedPercent, '
      'overBudget: $overBudget)';
}

/// 推送给桌面的不可变快照。
@immutable
class WidgetSnapshot {
  const WidgetSnapshot({
    required this.todaySchedules,
    required this.budgetProgress,
    required this.reconcileBadge,
    required this.updatedAt,
    this.ownerId = '',
  });

  /// 今日前 2 条安排（已截断）。
  final List<WidgetScheduleItem> todaySchedules;

  /// 本月预算进度。
  final WidgetBudgetProgress budgetProgress;

  /// 待核对件数（0 表示已清）。
  final int reconcileBadge;

  /// 快照生成时间。
  final DateTime updatedAt;

  /// 当前成员 id（可为空：未登录/背景数据缺失）。
  final String ownerId;

  /// 是否有任何可展示的数据；false 时原生显示「打开 LifeOS 记录今天」。
  bool get hasData =>
      todaySchedules.isNotEmpty ||
      budgetProgress.hasBudget ||
      reconcileBadge > 0;

  /// 待核对文案：`3 笔待核对` / `已清`。
  String get reconcileText => reconcileBadge > 0 ? '$reconcileBadge 笔待核对' : '已清';

  /// 推送时间文案 `HH:mm`。
  String get updatedAtLabel {
    final local = updatedAt.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}';
  }

  /// 写入 `home_widget` 的全部 key/value（顺序固定，便于测试）。
  Map<String, Object> toWidgetData() {
    final first = todaySchedules.isNotEmpty ? todaySchedules[0] : null;
    final second = todaySchedules.length > 1 ? todaySchedules[1] : null;
    return <String, Object>{
      WidgetKeys.hasData: hasData,
      WidgetKeys.scheduleCount: todaySchedules.length,
      WidgetKeys.schedule1Time: first?.time ?? '',
      WidgetKeys.schedule1Title: first?.title ?? '',
      WidgetKeys.schedule2Time: second?.time ?? '',
      WidgetKeys.schedule2Title: second?.title ?? '',
      ...budgetProgress.toWidgetData(),
      WidgetKeys.reconcileBadge: reconcileBadge,
      WidgetKeys.reconcileText: reconcileText,
      WidgetKeys.updatedAt: updatedAt.toIso8601String(),
      WidgetKeys.updatedAtLabel: updatedAtLabel,
      WidgetKeys.ownerId: ownerId,
    };
  }

  @override
  String toString() =>
      'WidgetSnapshot(schedules: $todaySchedules, budget: $budgetProgress, '
      'reconcileBadge: $reconcileBadge, updatedAt: $updatedAt, ownerId: $ownerId)';
}

/// 一次同步的结果。[ok] 为 false 表示平台不可用/调用失败，已优雅降级。
@immutable
class WidgetSyncResult {
  const WidgetSyncResult({required this.ok, this.savedKeys = 0, this.reason});

  const WidgetSyncResult.failed({this.savedKeys = 0, required this.reason})
    : ok = false;

  final bool ok;

  /// 已成功写入的 key 数量。
  final int savedKeys;

  /// 失败原因（仅用于日志/诊断）。
  final String? reason;

  bool get degraded => !ok;

  @override
  String toString() =>
      'WidgetSyncResult(ok: $ok, savedKeys: $savedKeys, reason: $reason)';
}

/// 小组件平台异常（桥接层在平台返回非 true 时抛出）。
class WidgetPlatformException implements Exception {
  const WidgetPlatformException(this.message);

  final String message;

  @override
  String toString() => 'WidgetPlatformException: $message';
}

/// 小组件平台桥接接口——测试注入 fake，不触达 MethodChannel。
abstract class WidgetBridge {
  /// 对应 `HomeWidget.saveWidgetData`。
  Future<void> saveWidgetData(String key, Object? value);

  /// 对应 `HomeWidget.updateWidget`（仅 Android）。
  Future<void> updateWidget({
    String? name,
    String? androidName,
    String? qualifiedAndroidName,
  });
}

/// 真实实现：转发到 `home_widget` 0.11.0。
class HomeWidgetBridge implements WidgetBridge {
  const HomeWidgetBridge();

  @override
  Future<void> saveWidgetData(String key, Object? value) async {
    final ok = await HomeWidget.saveWidgetData<Object?>(key, value);
    if (ok != true) {
      throw WidgetPlatformException('saveWidgetData($key) 返回 $ok');
    }
  }

  @override
  Future<void> updateWidget({
    String? name,
    String? androidName,
    String? qualifiedAndroidName,
  }) async {
    final ok = await HomeWidget.updateWidget(
      name: name,
      androidName: androidName,
      qualifiedAndroidName: qualifiedAndroidName,
    );
    if (ok != true) {
      throw WidgetPlatformException('updateWidget 返回 $ok');
    }
  }
}

/// 小组件服务。业务侧用 [WidgetService.instance]（或自建实例做测试）。
class WidgetService {
  WidgetService({WidgetBridge? bridge, DateTime Function()? clock})
    : _bridge = bridge ?? const HomeWidgetBridge(),
      _clock = clock ?? DateTime.now;

  /// 全局默认实例（真实平台桥接 + 系统时钟）。
  static final WidgetService instance = WidgetService();

  /// Android 原生 provider 类名（不带包名，home_widget 的 androidName 约定）。
  static const String androidProviderName = 'LifeOsWidgetProvider';

  /// 与 AndroidManifest 中 receiver 完全一致的类名。
  static const String qualifiedAndroidProviderName =
      'com.lifeos.lifeos_app.LifeOsWidgetProvider';

  /// `updateWidget(name: ...)` 使用的名称。
  static const String providerName = androidProviderName;

  final WidgetBridge _bridge;
  final DateTime Function() _clock;

  // ---------------------------------------------------------------------------
  // 快照构建（纯函数）
  // ---------------------------------------------------------------------------

  /// 从 AppState 构建快照。
  ///
  /// 复用首页 [HomeDashboardData.fromState] 的统计口径：今日支出/预算/待核对
  /// 都只统计当前成员（`currentMember.id`）的数据；`holidays` 用于判断今天是否
  /// 节假日（影响课程安排）。
  static WidgetSnapshot buildSnapshot(
    dynamic state, {
    DateTime? now,
    Set<String>? holidays,
    String ownerId = '',
  }) {
    final at = now ?? DateTime.now();
    final effectiveHolidays = holidays ?? AppState.cnHolidaySetFor(at.year);
    final data = HomeDashboardData.fromState(
      state,
      now: at,
      holidays: effectiveHolidays,
    );

    final items = data.schedule
        .take(kWidgetMaxSchedules)
        .map((item) {
          final title = _truncate(
            _singleLine(item.title),
            kWidgetMaxTitleRunes,
          );
          final time = _truncate(
            _singleLine(item.timeLabel),
            kWidgetMaxTimeRunes,
          );
          return WidgetScheduleItem(
            time: time.isEmpty ? '全天' : time,
            title: title.isEmpty ? '未命名安排' : title,
          );
        })
        .toList(growable: false);

    final badge = data.pendingCount < 0 ? 0 : data.pendingCount;
    final resolvedOwner = ownerId.trim().isNotEmpty
        ? ownerId.trim()
        : _ownerIdOf(state);

    return WidgetSnapshot(
      todaySchedules: items,
      budgetProgress: WidgetBudgetProgress.fromDashboard(data),
      reconcileBadge: badge,
      updatedAt: at,
      ownerId: resolvedOwner,
    );
  }

  /// 后台 isolate 用：从 AppState 的旧 SharedPreferences 缓存重建快照。
  ///
  /// 缓存字段与 `AppState._saveCache` 一一对应（`cache_transactions` 等）；
  /// 单个缓存损坏时按空列表容错，不影响其它区块。`memberSettings` 未持久化，
  /// 因此使用首页默认偏好；`currentMember` 仅含 `id`，用于按 owner 过滤。
  static WidgetSnapshot buildSnapshotFromCache(
    SharedPreferences prefs, {
    String? ownerId,
    DateTime? now,
    Set<String>? holidays,
  }) {
    final at = now ?? DateTime.now();
    final state = _CachedWidgetState.fromPrefs(prefs, ownerId: ownerId ?? '');
    return buildSnapshot(
      state,
      now: at,
      holidays: holidays ?? AppState.cnHolidaySetFor(at.year),
      ownerId: ownerId ?? '',
    );
  }

  /// 把当前 AppState 同步到桌面小组件。永不抛异常：平台不可用时返回 ok=false。
  ///
  /// 建议调用点：`AppState.init()` 完成后、`.saveCache()` 之后、App 回到前台
  /// （`AppLifecycleState.resumed`）时（见 docs/v18/patch-requests/widget-drift.md）。
  Future<WidgetSyncResult> syncFromState(dynamic state, {DateTime? now}) async {
    WidgetSnapshot snapshot;
    try {
      snapshot = buildSnapshot(state, now: now ?? _clock());
    } catch (e, st) {
      debugPrint('[WidgetService] 构建快照失败，跳过本次刷新: $e\n$st');
      return WidgetSyncResult.failed(reason: 'build_failed: $e');
    }
    return syncSnapshot(snapshot);
  }

  /// 把快照写入 home_widget 并触发 `ACTION_APPWIDGET_UPDATE`。
  Future<WidgetSyncResult> syncSnapshot(WidgetSnapshot snapshot) async {
    var saved = 0;
    try {
      final data = snapshot.toWidgetData();
      for (final entry in data.entries) {
        await _bridge.saveWidgetData(entry.key, entry.value);
        saved++;
      }
      await _bridge.updateWidget(
        name: providerName,
        androidName: androidProviderName,
        qualifiedAndroidName: qualifiedAndroidProviderName,
      );
      return WidgetSyncResult(ok: true, savedKeys: saved);
    } catch (e) {
      debugPrint('[WidgetService] 小组件同步失败，已降级忽略: $e');
      return WidgetSyncResult.failed(savedKeys: saved, reason: e.toString());
    }
  }

  // ---------------------------------------------------------------------------
  // 后台刷新（home_widget interactivity callback）
  // ---------------------------------------------------------------------------

  /// 注册后台刷新回调；桌面进程被回收时，小组件更新会唤醒 isolate 重建快照。
  ///
  /// 可选能力：返回 false 表示平台不支持/未实现，不影响前台 [syncFromState]。
  Future<bool> registerBackgroundRefresh() async {
    try {
      final ok = await HomeWidget.registerInteractivityCallback(
        lifeOsWidgetBackgroundCallback,
      );
      return ok ?? false;
    } catch (e) {
      debugPrint('[WidgetService] 注册小组件后台刷新失败（已忽略）: $e');
      return false;
    }
  }

  /// 后台回调里执行：读旧缓存 + ownerId → 构建快照 → 推送。
  Future<WidgetSyncResult?> refreshFromCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ownerId = await HomeWidget.getWidgetData<String>(WidgetKeys.ownerId);
      final snapshot = buildSnapshotFromCache(
        prefs,
        ownerId: ownerId ?? '',
        now: _clock(),
      );
      return await syncSnapshot(snapshot);
    } catch (e) {
      debugPrint('[WidgetService] 后台刷新失败（已忽略）: $e');
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // 小组件点击 → 深链动作
  // ---------------------------------------------------------------------------

  /// 解析小组件点击带来的 Uri。
  ///
  /// 支持 `lifeos://add_transaction`、`lifeos://universal_scan`，也兼容
  /// `lifeos://widget?action=add_transaction` 与路径形式 `lifeos:///add_transaction`。
  static WidgetLaunchAction actionFromUri(Uri? uri) {
    if (uri == null) return WidgetLaunchAction.none;
    final scheme = uri.scheme.toLowerCase();
    if (scheme.isNotEmpty && scheme != WidgetDeepLinks.scheme) {
      return WidgetLaunchAction.none;
    }
    final tokens = <String>[
      if (scheme == WidgetDeepLinks.scheme) uri.host.toLowerCase(),
      ...uri.pathSegments.map((s) => s.toLowerCase()),
      (uri.queryParameters['lifeos_widget_action'] ?? '').toLowerCase(),
      (uri.queryParameters['action'] ?? '').toLowerCase(),
    ];
    for (final token in tokens) {
      switch (token) {
        case 'add_transaction':
        case 'add-transaction':
        case 'addtransaction':
          return WidgetLaunchAction.addTransaction;
        case 'universal_scan':
        case 'universal-scan':
        case 'universalscan':
        case 'scan':
          return WidgetLaunchAction.universalScan;
        case 'pending_review':
        case 'pending-review':
        case 'pendingreview':
        case 'reconcile':
        case 'pending':
          return WidgetLaunchAction.openReconcile;
      }
    }
    return WidgetLaunchAction.none;
  }

  /// App 冷启动时读取小组件点击（`HomeWidget.initiallyLaunchedFromHomeWidget`）。
  Future<WidgetLaunchAction> handleInitialLaunch() async {
    try {
      final uri = await HomeWidget.initiallyLaunchedFromHomeWidget();
      return actionFromUri(uri);
    } catch (e) {
      debugPrint('[WidgetService] 读取小组件冷启动深链失败（已忽略）: $e');
      return WidgetLaunchAction.none;
    }
  }

  /// App 运行期间的小组件点击流（`HomeWidget.widgetClicked`）。
  Stream<WidgetLaunchAction> get launchActions => HomeWidget.widgetClicked
      .map(actionFromUri)
      .where((action) => action != WidgetLaunchAction.none);

  // ---------------------------------------------------------------------------
  // 内部工具
  // ---------------------------------------------------------------------------

  static String _ownerIdOf(dynamic state) {
    try {
      final dynamic member = state.currentMember;
      if (member is Map) {
        final id = member['id'];
        if (id != null) return id.toString().trim();
      }
    } catch (_) {
      // 状态对象没有 currentMember（如测试 fake）时视为未登录。
    }
    return '';
  }

  static String _singleLine(String raw) {
    return raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// 按 Unicode 码点截断，超出时保留 `maxRunes - 1` 个字符并追加「…」。
  static String _truncate(String raw, int maxRunes) {
    if (maxRunes <= 0) return '';
    final runes = raw.runes.toList(growable: false);
    if (runes.length <= maxRunes) return raw;
    if (maxRunes == 1) return '…';
    return '${String.fromCharCodes(runes.take(maxRunes - 1))}…';
  }
}

/// home_widget 后台回调入口：必须是顶层/静态函数并标注 `vm:entry-point`。
@pragma('vm:entry-point')
Future<void> lifeOsWidgetBackgroundCallback(Uri? uri) async {
  WidgetsFlutterBinding.ensureInitialized();
  // 后台 engine 会自动注册插件；显式再确保一次，旧版本 Flutter 上为幂等操作。
  try {
    DartPluginRegistrant.ensureInitialized();
  } catch (_) {
    // 测试环境/已注册时忽略。
  }
  await WidgetService.instance.refreshFromCache();
}

/// 只读缓存视图：字段名与 AppState 对齐，供 [HomeDashboardData.fromState] 读取。
class _CachedWidgetState {
  _CachedWidgetState({
    required this.transactions,
    required this.budgets,
    required this.courses,
    required this.todos,
    required this.exams,
    required this.homework,
    required this.packages,
    required this.taskHandoffs,
    required this.subscriptions,
    required this.messages,
    required this.shopping,
    required this.familyPhotos,
    required this.tripMemories,
    required this.termStartDate,
    required this.sceneMode,
    required this.currentMember,
  });

  factory _CachedWidgetState.fromPrefs(
    SharedPreferences prefs, {
    required String ownerId,
  }) {
    List<Map<String, dynamic>> decodeList(String key) {
      final raw = prefs.getString(key);
      if (raw == null || raw.trim().isEmpty) return const [];
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! List) return const [];
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList(growable: false);
      } catch (_) {
        return const [];
      }
    }

    final memberId = ownerId.trim();
    return _CachedWidgetState(
      transactions: decodeList('cache_transactions'),
      budgets: decodeList('cache_budgets'),
      courses: decodeList('cache_courses'),
      todos: decodeList('cache_todos'),
      exams: decodeList('cache_exams'),
      homework: decodeList('cache_homework'),
      packages: decodeList('cache_packages'),
      taskHandoffs: decodeList('cache_task_handoffs'),
      subscriptions: decodeList('cache_subscriptions'),
      messages: decodeList('cache_messages'),
      shopping: decodeList('cache_shopping'),
      familyPhotos: decodeList('cache_family_photos'),
      tripMemories: decodeList('cache_trip_memories'),
      termStartDate: prefs.getString('term_start_date') ?? '2026-09-07',
      // 保留旧缓存值；v2.0 场景自动推断由 AppState 在启动/回前台时刷新。
      sceneMode: prefs.getString('scene_mode') ?? 'student',
      currentMember: memberId.isEmpty
          ? null
          : <String, dynamic>{'id': memberId},
    );
  }

  final List<Map<String, dynamic>> transactions;
  final List<Map<String, dynamic>> budgets;
  final List<Map<String, dynamic>> courses;
  final List<Map<String, dynamic>> todos;
  final List<Map<String, dynamic>> exams;
  final List<Map<String, dynamic>> homework;
  final List<Map<String, dynamic>> packages;
  final List<Map<String, dynamic>> taskHandoffs;
  final List<Map<String, dynamic>> subscriptions;
  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>> shopping;
  final List<Map<String, dynamic>> familyPhotos;
  final List<Map<String, dynamic>> tripMemories;
  final String termStartDate;
  final String sceneMode;
  final Map<String, dynamic>? currentMember;

  /// memberSettings 未落盘到 SharedPreferences，背景快照使用默认偏好。
  Object? get memberSettings => null;

  int get pendingOutboxCount => 0;

  int get failedOutboxCount => 0;

  List<Map<String, dynamic>> get activeMembers => const [];
}
