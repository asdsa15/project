import 'dart:async';

import 'package:flutter/material.dart';

/// 监听 App 回到前台时消费原生侧暂存的分享文本（Android ACTION_SEND → 收集箱）。
///
/// 分享目标 Activity 为 singleTop：热启动时系统走 onNewIntent 而不是重建页面，
/// 只在 initState 里读取一次会漏掉「App 已在后台 → 从别的应用分享过来」的场景。
/// 因此除了启动时消费一次，还在每次 resumed 时再消费一次（原生侧 consume 后即清空，
/// 不会重复入库）。
///
/// 身份门槛（readyKey/readiness）：只有当前已确认身份、分区与 outbox 绑定都就绪时
/// readyKey 才返回非空分区键；未确认（冷启动 / 切号确认窗口）一律不读取原生草稿，
/// 原生侧的持久草稿原样保留，因此也不会在确认前把分享误记到旧账号。
/// 身份从「未就绪」变为就绪、或从一个已就绪分区切到另一个已就绪分区时，
/// 通过 [readiness]（通常是 AppState）自动补消费一次；同一分区重复通知不会重复消费。
class SharedTextInboxWatcher with WidgetsBindingObserver {
  SharedTextInboxWatcher({
    this.consume,
    this.onSaved,
    this.consumeWithId,
    this.onSavedWithId,
    this.readyKey,
    this.readiness,
  }) : assert(
         (consume != null && onSaved != null) ||
             (consumeWithId != null && onSavedWithId != null),
       );

  /// 兼容旧调用：仅回传分享文本。
  final Future<String?> Function()? consume;
  final void Function(String text)? onSaved;

  /// 新调用：回传入库后的条目 id 与文本，供提示条「查看」直达该条。
  final Future<({String id, String text})?> Function()? consumeWithId;
  final void Function(String id, String text)? onSavedWithId;

  /// 就绪探针：返回当前可安全消费的账号分区键；null 表示身份未确认/分区未绑定，禁止消费。
  /// 为 null（未提供）时保持旧行为（不设门槛，由调用方保证时机）。
  final String? Function()? readyKey;

  /// 就绪状态变化来源（通常是 AppState 这个 ChangeNotifier）。
  final Listenable? readiness;

  bool _consuming = false;
  bool _rerunRequested = false;
  String? _lastReadyKey;
  bool _hasLastReadyKey = false;

  void attach() {
    WidgetsBinding.instance.addObserver(this);
    readiness?.addListener(_onReadinessChanged);
    // 已经就绪时挂载即补消费；未就绪时什么也不做。
    _onReadinessChanged();
  }

  void detach() {
    readiness?.removeListener(_onReadinessChanged);
    WidgetsBinding.instance.removeObserver(this);
  }

  String? _probeReadyKey() {
    final probe = readyKey;
    if (probe == null) return null;
    try {
      return probe();
    } catch (e) {
      debugPrint('读取分享消费条件失败：$e');
      return null;
    }
  }

  /// 只在「未就绪 → 就绪」或「就绪分区 A → 就绪分区 B」时触发；
  /// 未就绪时清掉记录，这样切号窗口（A → 未确认 → A/B）结束后都会重新补消费。
  void _onReadinessChanged() {
    if (readyKey == null) return;
    final key = _probeReadyKey();
    if (key == null) {
      _hasLastReadyKey = false;
      _lastReadyKey = null;
      return;
    }
    if (_hasLastReadyKey && _lastReadyKey == key) return;
    _hasLastReadyKey = true;
    _lastReadyKey = key;
    unawaited(consumeNow());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(consumeNow());
  }

  /// 立即消费一次原生侧暂存的分享文本；重入时直接返回。
  Future<void> consumeNow() async {
    if (_consuming) {
      // 身份在消费过程中就绪/切换：记下来，等本次结束再串行补一次。
      if (readyKey == null || _probeReadyKey() != null) _rerunRequested = true;
      return;
    }
    if (readyKey != null && _probeReadyKey() == null) return;
    _consuming = true;
    _rerunRequested = false;
    try {
      final savedWithId = consumeWithId;
      if (savedWithId != null) {
        final saved = await savedWithId();
        if (saved != null && saved.text.isNotEmpty) {
          onSavedWithId?.call(saved.id, saved.text);
        }
      } else {
        final text = await consume!();
        if (text != null && text.isNotEmpty) onSaved?.call(text);
      }
    } catch (e) {
      debugPrint('读取分享文本失败：$e');
    } finally {
      _consuming = false;
      if (_rerunRequested) {
        _rerunRequested = false;
        scheduleMicrotask(() => unawaited(consumeNow()));
      }
    }
  }
}

/// 在当前/下一帧结束后弹出「已存入收集箱」提示。
///
/// 冷启动时首次消费可能早于首页 Scaffold 挂载：此刻 `GlobalKey.currentContext` 还是 null，
/// 直接弹会被静默丢掉。推迟到帧结束后再取 context / ScaffoldMessenger 即可稳定显示；
/// 热启动时同样生效（只是晚一帧）。
void showSharedSavedHintAfterFrame(
  GlobalKey<ScaffoldState> scaffoldKey, {
  VoidCallback? onOpen,
}) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = scaffoldKey.currentContext;
    if (ctx == null) return;
    ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(
      SnackBar(
        content: const Text('已存入收集箱'),
        action: onOpen == null
            ? null
            : SnackBarAction(label: '查看', onPressed: onOpen),
      ),
    );
  });
  WidgetsBinding.instance.scheduleFrame();
}
