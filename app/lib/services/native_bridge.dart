import 'dart:convert';
import 'package:flutter/services.dart';

class NativeBridge {
  static const _channel = MethodChannel('com.lifeos/native');

  static Future<void> enableReminders() => _channel.invokeMethod<void>('enableReminders');

  static Future<bool> setReminders(List<Map<String,dynamic>> plan) async =>
      await _channel.invokeMethod<bool>('setReminders',jsonEncode(plan)) ?? false;

  static Future<bool> hasUsagePermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasUsagePermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openUsageSettings() async {
    await _channel.invokeMethod('openUsageSettings');
  }

  static Future<Map<String, dynamic>?> getYesterdayScreenStats() async {
    final res = await _channel.invokeMapMethod<String, dynamic>('getYesterdayScreenStats');
    return res;
  }

  static Future<bool> hasNotificationPermission() async {
    try {
      return await _channel.invokeMethod<bool>('hasNotificationPermission') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openNotificationSettings() async {
    await _channel.invokeMethod('openNotificationSettings');
  }

  static Future<void> ackPayment(String hash) =>
      _channel.invokeMethod<void>('ackPayment', hash);

  /// v1.9：确认/忽略本机待核对通知后，从原生 review_queue_json 中移除该条
  /// （MainActivity 已处理 'ackPaymentReview'）。
  ///
  /// v2.3 B3：**不再吞掉原生异常** —— 调用方（[NativePaymentReviewService]）需要在
  /// ack 失败时保留「待移除记录」，下次只重试 ack 而不再写账。旧调用方仍可走
  /// [ackPaymentReview]（内部容错）保持兼容。
  static Future<void> ackPaymentReviewStrict(String reviewId) async {
    await _channel.invokeMethod<void>('ackPaymentReview', reviewId);
  }

  /// 兼容旧行为：方法缺失/异常时容错忽略（本地缓存由调用方决定）。
  static Future<void> ackPaymentReview(String reviewId) async {
    try {
      await ackPaymentReviewStrict(reviewId);
    } catch (_) {
      // 非 Android / 旧版原生未实现：忽略
    }
  }

  static Future<List<Map<String, dynamic>>> drainPendingPayments() async {
    try {
      final raw = await _channel.invokeMethod<String>('drainPendingPayments') ?? '[]';
      return (jsonDecode(raw) as List<dynamic>).cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  /// 原生人工核对队列（review_queue_json，只读，与待入账 queue_json 物理隔离）。
  /// 歧义/状态不明/方向冲突的支付通知只会进这里，不会自动入账。
  /// 原生端返回 JSON 字符串（也兼容直接返回 List）；方法缺失/返回非法时容错返回 []。
  static Future<List<Map<String, dynamic>>> drainPendingPaymentReviews() async {
    try {
      final raw =
          await _channel.invokeMethod<dynamic>('drainPendingPaymentReviews');
      final dynamic decoded =
          raw is String ? (raw.isEmpty ? const [] : jsonDecode(raw)) : raw;
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// 原生提醒审计事件（ReminderReceiver 写入：发布/未送达/划掉/打开，只读不清空）。
  /// 原生端返回 JSON 字符串（也兼容直接返回 List）；方法缺失/返回非法时容错返回 []。
  static Future<List<Map<String, dynamic>>> drainReminderEvents() async {
    try {
      final raw = await _channel.invokeMethod<dynamic>('drainReminderEvents');
      final dynamic decoded =
          raw is String ? (raw.isEmpty ? const [] : jsonDecode(raw)) : raw;
      if (decoded is! List) return [];
      return decoded
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<String?> consumeSharedText() async {
    try {
      return await _channel.invokeMethod<String>('consumeSharedText');
    } catch (_) {
      return null;
    }
  }

  /// 两阶段读取分享草稿：只读取最早一条，**不清除**原生草稿。
  ///
  /// 新版原生返回 `{id, text}`（持久化在 SharedPreferences，进程被杀也不丢），
  /// 入箱成功后必须调用 [ackSharedDraft] 才会删除。
  ///
  /// 兼容旧原生/旧测试桩：
  /// - 方法不存在（MissingPluginException / NOT_IMPLEMENTED）或对未知方法直接返回 null 时，
  ///   退回旧的一次性 [consumeSharedText]（id 为空，表示原生侧已清除、由 Dart 侧记录兜底）。
  /// - 新版原生没有草稿时 peek 也返回 null，此时再调用旧接口同样返回 null，不会误删草稿
  ///   （有草稿时 peek 一定先返回非空 map，不会走到旧接口）。
  static Future<SharedTextDraft?> peekSharedDraft() async {
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('peekSharedText');
      if (res == null) return await _consumeLegacySharedDraft();
      final text = res['text']?.toString() ?? '';
      if (text.trim().isEmpty) return null;
      return SharedTextDraft(id: res['id']?.toString() ?? '', text: text);
    } on MissingPluginException {
      return await _consumeLegacySharedDraft();
    } on PlatformException catch (e) {
      if (e.code == 'NOT_IMPLEMENTED') return await _consumeLegacySharedDraft();
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<SharedTextDraft?> _consumeLegacySharedDraft() async {
    final text = await consumeSharedText();
    if (text == null || text.trim().isEmpty) return null;
    // id 为空：旧接口没有草稿 id，也没有 ack 步骤。
    return SharedTextDraft(id: '', text: text);
  }

  /// 确认分享草稿已经保存进收集箱，删除原生持久草稿。
  /// 返回 true 表示原生侧已清除（或旧接口本来就无草稿 id）；false 表示删除失败、可下次重试。
  static Future<bool> ackSharedDraft(String id) async {
    if (id.isEmpty) return true;
    try {
      final ok = await _channel.invokeMethod<bool>('ackSharedText', id);
      return ok ?? true;
    } catch (_) {
      return false;
    }
  }

  /// 申请 Android 10+ 媒体位置权限（ACCESS_MEDIA_LOCATION），防止系统剥离相册原图 EXIF GPS 坐标。
  static Future<bool> requestMediaLocationPermission() async {
    try {
      return await _channel.invokeMethod<bool>('requestMediaLocationPermission') ?? true;
    } catch (_) {
      return true;
    }
  }

  /// 打开系统文件选择器读取一个文本文件（CSV/TSV 账单）。
  /// 原生端读取 URI（≤2MB，UTF-8 去 BOM，非法 UTF-8 回退 GBK），返回 {name, content}；取消返回 null。
  /// 非 Android / 测试环境没有原生实现时会抛 MissingPluginException，由调用方 catch 并提示。
  static Future<Map<String, String>?> pickTextFile() =>
      _channel.invokeMapMethod<String, String>('pickTextFile');

  /// 设置专注计时结束闹钟（独立于每日提醒的 PendingIntent，不会被其重排取消）。
  static Future<bool> scheduleFocusAlarm(int atMillis, String title, String body) async =>
      await _channel.invokeMethod<bool>('scheduleFocusAlarm', {
        'atMillis': atMillis,
        'title': title,
        'body': body,
      }) ?? false;

  /// 取消专注计时结束闹钟。
  static Future<void> cancelFocusAlarm() => _channel.invokeMethod<void>('cancelFocusAlarm');

  /// v2.5.9：主动扫描通知栏中尚未划掉的支付通知（补救漏记）。
  static Future<int> scanActivePaymentNotifications() async {
    try {
      return await _channel.invokeMethod<int>('scanActivePaymentNotifications') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// v2.5.9：标记最近一次自动记账中断提示已核对。
  static Future<bool> ackCaptureOutage() async {
    try {
      return await _channel.invokeMethod<bool>('ackCaptureOutage') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 读取「分享到 LifeOS 音乐」的歌名文本并清除（原生独立存储，不进收集箱）。
  static Future<String?> consumeMusicShareText() async {
    try {
      final s = await _channel.invokeMethod<String>('consumeMusicShareText');
      final t = s?.trim() ?? '';
      return t.isEmpty ? null : t;
    } catch (_) {
      return null;
    }
  }

  /// 按需录制指定时长（默认 6 秒）16kHz 单声道 WAV，返回 base64（仅识曲按钮触发，含原生权限申请）。
  static Future<String?> recordAudioSample({int durationMs = 6000}) {
    return _channel.invokeMethod<String>('recordAudioSample', <String, dynamic>{
      'durationMs': durationMs,
    });
  }
}

/// 原生持久化的分享草稿（两阶段 peek/ack）。
class SharedTextDraft {
  const SharedTextDraft({required this.id, required this.text});

  /// 原生草稿 id（同时作为收件箱本地条目 id，重试/重复 resume 不会生成第二条）。
  /// 旧版原生一次性 consume 返回的草稿此值为空。
  final String id;
  final String text;
}
