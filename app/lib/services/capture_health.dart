// 自动记账健康检查（v1.6）。
//
// 原生通道：com.lifeos/native（见 android/.../MainActivity.kt）
// - getCaptureHealth                 → JSON 字符串（通知使用权 / 电池优化 / 最近捕获 / 待处理条数）
// - isIgnoringBatteryOptimizations   → bool
// - openNotificationSettings         → bool（是否成功派发）
// - openBatteryOptimizationSettings  → bool（请求忽略 → 电池优化列表 → 应用详情页多级兜底）
// - openAutoStartSettings            → bool（厂商自启动页 → 应用详情页多级兜底）
//
// 所有平台调用都捕获异常：非 Android（MissingPluginException）、旧版原生未实现或返回格式异常时
// 返回安全默认值，界面如实显示「暂时无法读取」而不是误报为「未开启」。
// 本文件同时提供纯逻辑（状态判定、横幅触发条件、时间格式化），便于独立单测。

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_state.dart';

/// 原生通道名称（与 MainActivity.kt 的 channelName 一致）。
const String kNativeChannelName = 'com.lifeos/native';

/// 超过该时长没有新的支付通知捕获，提示「可能被系统限制」。
const Duration kCaptureStaleAfter = Duration(hours: 24);

// ---------------------------------------------------------------------------
// 原生值解析（宽容处理，任何异常/缺字段都回退到安全默认值）
// ---------------------------------------------------------------------------

bool _asBool(dynamic value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) return value.trim().toLowerCase() == 'true';
  return false;
}

String _asString(dynamic value, String fallback) {
  if (value is String && value.trim().isNotEmpty) return value.trim();
  return fallback;
}

int _asNonNegativeInt(dynamic value) {
  int parsed = 0;
  if (value is num) {
    parsed = value.isFinite ? value.toInt() : 0;
  } else if (value is String) {
    parsed = int.tryParse(value.trim()) ?? 0;
  }
  return parsed < 0 ? 0 : parsed;
}

/// 最近捕获时间兼容两种原生格式：epoch 毫秒（num）或 ISO-8601 字符串；无效值返回 null。
DateTime? _asDateTime(dynamic value) {
  if (value == null) return null;
  if (value is num) {
    final ms = value.isFinite ? value.toInt() : 0;
    if (ms <= 0) return null;
    try {
      return DateTime.fromMillisecondsSinceEpoch(ms);
    } catch (_) {
      return null;
    }
  }
  if (value is String && value.trim().isNotEmpty) {
    return DateTime.tryParse(value.trim())?.toLocal();
  }
  return null;
}

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

/// 自动记账健康快照。
@immutable
class CaptureHealth {
  const CaptureHealth({
    required this.available,
    required this.notificationAccess,
    required this.batteryOptimizationIgnored,
    required this.batteryOptimizationSupported,
    this.listenerConnected,
    this.lastHeartbeatAt,
    this.autostartSettingsAvailable = 'unknown',
    this.manufacturer = '',
    this.lastEventAt,
    this.pendingPaymentCount = 0,
    this.pendingReviewCount = 0,
    this.outageStartAt,
    this.outageEndAt,
    this.outageAcked = true,
    this.recentDiag = const <Map<String, dynamic>>[],
  });

  /// 原生端是否成功返回并解析了健康数据；false 表示非 Android / 通道异常 / 数据不可解析。
  final bool available;

  /// 是否已开启「通知使用权」（NotificationListenerService 已连接）。
  final bool notificationAccess;

  /// 监听服务当前是否在线（心跳确认）；null 表示旧版原生未上报。
  final bool? listenerConnected;

  /// 监听服务最近一次心跳时间；null 表示尚未收到。
  final DateTime? lastHeartbeatAt;

  /// 是否已加入电池优化白名单（忽略电池优化）。
  final bool batteryOptimizationIgnored;

  /// 系统是否支持电池优化白名单（Android 6.0+）。
  final bool batteryOptimizationSupported;

  /// 自启动设置可检测性。Android 没有标准 API，原生固定返回 'unknown'。
  final String autostartSettingsAvailable;

  /// 厂商（Build.MANUFACTURER），用于展示对应的自启动手动指引。
  final String manufacturer;

  /// 最近一次捕获到支付通知的时间（本地时区）；null 表示尚未捕获或无法读取。
  final DateTime? lastEventAt;

  /// 待确认（待导入）支付条数。
  final int pendingPaymentCount;

  /// 待人工核对的支付条数（金额/方向不明确，不会自动入账）。
  final int pendingReviewCount;

  /// v2.5.9：最近一次检测到的服务中断时段（过夜被杀/断连 >= 2h）与是否已核对。
  final DateTime? outageStartAt;
  final DateTime? outageEndAt;
  final bool outageAcked;

  /// v2.5.9：最近 20 条支付通道通知的脱敏诊断摘要（排查漏记原因）。
  final List<Map<String, dynamic>> recentDiag;

  bool get hasUnackedOutage =>
      !outageAcked &&
      outageStartAt != null &&
      outageEndAt != null &&
      outageEndAt!.isAfter(outageStartAt!);

  String get outageSummaryText {
    if (!hasUnackedOutage) return '';
    final s = outageStartAt!;
    final e = outageEndAt!;
    final diff = e.difference(s);
    final hours = diff.inMinutes >= 90
        ? '${(diff.inMinutes / 60).toStringAsFixed(1)} 小时'
        : '${diff.inMinutes} 分钟';
    String hm(DateTime d) =>
        '${d.month}/${d.day} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    return '监听服务曾中断约 $hours（${hm(s)} ~ ${hm(e)}），期间支付可能漏记，请核对补录';
  }

  /// 安全默认值：非 Android、旧版原生未实现或通道异常时使用。
  factory CaptureHealth.unavailable() => const CaptureHealth(
    available: false,
    notificationAccess: false,
    batteryOptimizationIgnored: false,
    batteryOptimizationSupported: false,
  );

  /// 解析原生 `getCaptureHealth` 的返回值（JSON 字符串或 Map）。
  /// 空值、非法 JSON、非 Map、字段类型异常都不会抛出，而是回退到安全默认值。
  factory CaptureHealth.fromNative(dynamic raw) {
    try {
      dynamic data = raw;
      if (data is String) {
        if (data.trim().isEmpty) return CaptureHealth.unavailable();
        data = jsonDecode(data);
      }
      if (data is! Map) return CaptureHealth.unavailable();
      return CaptureHealth(
        available: true,
        notificationAccess: _asBool(data['notification_access']),
        listenerConnected: data.containsKey('listener_connected')
            ? _asBool(data['listener_connected'])
            : null,
        lastHeartbeatAt: _asDateTime(data['last_heartbeat_at']),
        batteryOptimizationIgnored: _asBool(
          data['battery_optimization_ignored'],
        ),
        batteryOptimizationSupported: data.containsKey(
          'battery_optimization_supported',
        )
            ? _asBool(data['battery_optimization_supported'])
            : true,
        autostartSettingsAvailable: _asString(
          data['autostart_settings_available'],
          'unknown',
        ),
        manufacturer: _asString(data['manufacturer'], ''),
        lastEventAt: _asDateTime(data['last_event_at']),
        pendingPaymentCount: _asNonNegativeInt(data['pending_payment_count']),
        pendingReviewCount: _asNonNegativeInt(data['pending_review_count']),
        outageStartAt: _asDateTime(data['outage_start_at']),
        outageEndAt: _asDateTime(data['outage_end_at']),
        outageAcked: data.containsKey('outage_acked') ? _asBool(data['outage_acked']) : true,
        recentDiag: (() {
          try {
            final rawDiag = data['recent_diag'];
            final decoded = rawDiag is String ? jsonDecode(rawDiag) : rawDiag;
            if (decoded is List) {
              return decoded
                  .whereType<Map>()
                  .map((e) => Map<String, dynamic>.from(e))
                  .toList(growable: false);
            }
          } catch (_) {}
          return const <Map<String, dynamic>>[];
        })(),
      );
    } catch (_) {
      return CaptureHealth.unavailable();
    }
  }

  /// 待处理的支付条目总数（待确认 + 待核对）。
  int get pendingTotal => pendingPaymentCount + pendingReviewCount;

  /// 距最近一次捕获的时长；从未捕获返回 null，时钟回拨等负值按 0 处理。
  Duration? captureAge(DateTime now) {
    final last = lastEventAt;
    if (last == null) return null;
    final diff = now.difference(last);
    return diff.isNegative ? Duration.zero : diff;
  }
}

/// 健康页/横幅整体判定结果（纯逻辑，可单测）。
enum AutoRecordOverall {
  /// 原生数据不可用（非 Android / 通道异常）。
  unavailable,

  /// 通知使用权未开启——自动记账不会捕获任何支付。
  notificationOff,

  /// 已开启且有最近捕获，但还没加入电池优化白名单。
  needsKeepAlive,

  /// 已开启（已加白名单），但还没有捕获到任何支付通知。
  waitingFirstCapture,

  /// 超过 24 小时没有新的捕获。只说明「近期暂无新捕获」，不等于掉线或权限异常：
  /// 近期没有用微信 / 支付宝 / 银行支付时同样会停在这里。
  stale,

  /// 已开启、已加白名单、24 小时内有捕获。
  healthy,
}

/// 综合判定自动记账健康状态（判定顺序：不可用 → 未开启 → 超时 → 建议保活 → 等待首条 → 正常）。
AutoRecordOverall autoRecordOverall(
  CaptureHealth health, {
  required DateTime now,
  Duration staleAfter = kCaptureStaleAfter,
}) {
  if (!health.available) return AutoRecordOverall.unavailable;
  if (!health.notificationAccess) return AutoRecordOverall.notificationOff;
  final last = health.lastEventAt;
  if (last != null && now.difference(last) > staleAfter) {
    return AutoRecordOverall.stale;
  }
  if (health.batteryOptimizationSupported &&
      !health.batteryOptimizationIgnored) {
    return AutoRecordOverall.needsKeepAlive;
  }
  if (last == null) return AutoRecordOverall.waitingFirstCapture;
  return AutoRecordOverall.healthy;
}

/// 最近捕获的新鲜度（健康页第 4 步用）。
enum CaptureFreshness {
  /// 原生数据不可用。
  unknown,

  /// 已开启但尚未捕获到任何支付通知。
  never,

  /// 24 小时内有捕获。
  fresh,

  /// 超过 24 小时没有新的捕获。
  stale,
}

/// 判定最近捕获的新鲜度。
CaptureFreshness captureFreshness(
  CaptureHealth health, {
  required DateTime now,
  Duration staleAfter = kCaptureStaleAfter,
}) {
  if (!health.available) return CaptureFreshness.unknown;
  final last = health.lastEventAt;
  if (last == null) return CaptureFreshness.never;
  return now.difference(last) > staleAfter
      ? CaptureFreshness.stale
      : CaptureFreshness.fresh;
}

/// 横幅触发原因。
enum AutoRecordBannerReason {
  /// 无需展示（健康、通道不可用，或 ≥24h 内已捕获）。
  none,

  /// 通知使用权未开启。
  notificationOff,

  /// 已开启但还没有捕获过任何支付通知。
  waitingFirstCapture,

  /// 超过 24 小时没有新的捕获（只表示近期没有捕获到支付，不等于掉线或权限异常）。
  stale,
}

/// 判定记账页横幅是否展示及文案类型（只依据原生健康数据；不展示弹窗）。
AutoRecordBannerReason autoRecordBannerReason(
  CaptureHealth health, {
  required DateTime now,
  Duration staleAfter = kCaptureStaleAfter,
}) {
  if (!health.available) return AutoRecordBannerReason.none;
  if (!health.notificationAccess) return AutoRecordBannerReason.notificationOff;
  final last = health.lastEventAt;
  if (last == null) return AutoRecordBannerReason.waitingFirstCapture;
  if (now.difference(last) > staleAfter) return AutoRecordBannerReason.stale;
  return AutoRecordBannerReason.none;
}

// ---------------------------------------------------------------------------
// 文案辅助（纯函数）
// ---------------------------------------------------------------------------

/// 把最近捕获时间格式化为「刚刚 / N 分钟前 / N 小时前 / N 天前」；从未捕获返回「尚未捕获」。
String formatCaptureAge(DateTime? last, DateTime now) {
  if (last == null) return '尚未捕获';
  var diff = now.difference(last);
  if (diff.isNegative) diff = Duration.zero;
  if (diff.inMinutes < 1) return '刚刚';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
  if (diff.inHours < 24) return '${diff.inHours} 小时前';
  return '${diff.inDays} 天前';
}

/// 把最近捕获时间格式化为本地 `yyyy-MM-dd HH:mm`；null 返回空串。
String formatCaptureTime(DateTime? last) {
  if (last == null) return '';
  final local = last.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

/// 按厂商给出「自启动 / 后台运行」手动检查指引（系统没有标准 API，只能靠用户确认）。
String autostartGuidance(String manufacturer) {
  final m = manufacturer.trim().toUpperCase();
  if (m.contains('HONOR') || m.contains('HUAWEI')) {
    return '荣耀/华为：设置 → 应用 → 应用启动管理 → 找到 LifeOS，关闭「自动管理」，'
        '打开允许自启动、允许关联启动、允许后台活动。';
  }
  if (m.contains('XIAOMI') || m.contains('REDMI') || m.contains('POCO')) {
    return '小米/红米：设置 → 应用设置 → 应用管理 → LifeOS → 自启动，并进入省电策略选择「无限制」。';
  }
  if (m.contains('OPPO') || m.contains('REALME') || m.contains('ONEPLUS')) {
    return 'OPPO/一加/realme：设置 → 应用 → 应用管理 → LifeOS → 耗电管理，'
        '允许自启动、允许后台运行。';
  }
  if (m.contains('VIVO') || m.contains('IQOO')) {
    return 'vivo/iQOO：设置 → 应用与权限 → 权限管理 → 自启动，允许 LifeOS 自启动，并在电池设置里允许后台高耗电。';
  }
  if (m.contains('SAMSUNG')) {
    return '三星：设置 → 电池 → 后台使用限制，把 LifeOS 加入「从不休眠的应用」。';
  }
  return '在系统设置中允许 LifeOS 自启动与后台运行；不同品牌入口不同，'
      '若自动跳转未直达，请在应用详情 → 电池/省电管理中手动允许。';
}

// ---------------------------------------------------------------------------
// 原生桥封装
// ---------------------------------------------------------------------------

/// 自动记账健康检查与系统设置跳转的 MethodChannel 封装。
///
/// 可注入 [channel]（测试用 mock）；也可以直接继承并覆写方法作为 Fake。
class CaptureHealthService {
  CaptureHealthService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(kNativeChannelName);

  final MethodChannel _channel;

  /// 读取原生健康快照，并与本机账单列表中最新一条自动捕获流水的时间取较大值，
  /// 确保健康状态与实际已捕获账单完全一致（含升级前已捕获的流水）。
  Future<CaptureHealth> fetch() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('getCaptureHealth');
      final native = CaptureHealth.fromNative(raw);
      if (!native.available) return native;
      final txLatest = _latestCapturedTxTime();
      if (txLatest != null &&
          (native.lastEventAt == null || txLatest.isAfter(native.lastEventAt!))) {
        unawaited(recordCaptureEvent(txLatest));
        return CaptureHealth(
          available: native.available,
          notificationAccess: native.notificationAccess,
          listenerConnected: native.listenerConnected,
          lastHeartbeatAt: native.lastHeartbeatAt,
          batteryOptimizationIgnored: native.batteryOptimizationIgnored,
          batteryOptimizationSupported: native.batteryOptimizationSupported,
          autostartSettingsAvailable: native.autostartSettingsAvailable,
          manufacturer: native.manufacturer,
          lastEventAt: txLatest,
          pendingPaymentCount: native.pendingPaymentCount,
          pendingReviewCount: native.pendingReviewCount,
          outageStartAt: native.outageStartAt,
          outageEndAt: native.outageEndAt,
          outageAcked: native.outageAcked,
          recentDiag: native.recentDiag,
        );
      }
      return native;
    } catch (_) {
      return CaptureHealth.unavailable();
    }
  }

  static DateTime? _latestCapturedTxTime() {
    final s = AppState.activeInstance;
    if (s == null) return null;
    DateTime? latest;
    for (final tx in s.transactions) {
      if (tx['deleted_at'] != null || tx['is_deleted'] == true) continue;
      final src = (tx['source'] ?? '').toString().trim().toLowerCase();
      final dedup = (tx['dedup_hash'] ?? '').toString().trim();
      final isAuto =
          dedup.isNotEmpty ||
          src.contains('auto') ||
          src.contains('notification') ||
          src.contains('sms') ||
          src.contains('payment_event');
      if (!isAuto) continue;
      final rawTs = (tx['occurred_at'] ?? tx['created_at'] ?? '').toString().trim();
      final parsed = DateTime.tryParse(rawTs)?.toLocal();
      if (parsed == null) continue;
      if (latest == null || parsed.isAfter(latest)) latest = parsed;
    }
    return latest;
  }

  /// 是否已加入电池优化白名单；异常时返回 false。
  Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(
        'isIgnoringBatteryOptimizations',
      );
      return _asBool(raw);
    } catch (_) {
      return false;
    }
  }

  /// 打开系统「通知使用权」列表页；成功派发返回 true。
  Future<bool> openNotificationSettings() => _invokeOpen('openNotificationSettings');

  /// 打开电池优化设置（请求忽略 → 系统电池优化列表 → 应用详情页兜底）；成功派发返回 true。
  Future<bool> openBatteryOptimizationSettings() =>
      _invokeOpen('openBatteryOptimizationSettings');

  /// 打开厂商自启动/后台管理页（失败回退应用详情页）；成功派发返回 true。
  Future<bool> openAutoStartSettings() => _invokeOpen('openAutoStartSettings');

  /// 任一捕获路径成功时同步刷新原生 `last_event_at` 水位（通知/短信/自动入账/待核对/待导入）。
  Future<void> recordCaptureEvent(DateTime at) async {
    try {
      await _channel.invokeMethod<dynamic>(
        'recordCaptureEvent',
        at.millisecondsSinceEpoch,
      );
    } catch (_) {
      // 非 Android 或测试环境忽略。
    }
  }

  /// 主动触发 NotificationListenerService.requestRebind 拉起假死服务。
  Future<bool> rebindCaptureService() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('rebindCaptureService');
      return _asBool(raw);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _invokeOpen(String method) async {
    try {
      final raw = await _channel.invokeMethod<dynamic>(method);
      return raw != false;
    } catch (_) {
      return false;
    }
  }
}
