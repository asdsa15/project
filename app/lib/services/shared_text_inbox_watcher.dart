import 'dart:async';

import 'package:flutter/material.dart';

/// 监听 App 回到前台时消费原生侧暂存的分享文本（Android ACTION_SEND → 收集箱）。
///
/// 分享目标 Activity 为 singleTop：热启动时系统走 onNewIntent 而不是重建页面，
/// 只在 initState 里读取一次会漏掉「App 已在后台 → 从别的应用分享过来」的场景。
/// 因此除了启动时消费一次，还在每次 resumed 时再消费一次（原生侧 consume 后即清空，
/// 不会重复入库）。
class SharedTextInboxWatcher with WidgetsBindingObserver {
  SharedTextInboxWatcher({required this.consume, required this.onSaved});

  final Future<String?> Function() consume;
  final void Function(String text) onSaved;

  bool _consuming = false;

  void attach() => WidgetsBinding.instance.addObserver(this);

  void detach() => WidgetsBinding.instance.removeObserver(this);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(consumeNow());
  }

  /// 立即消费一次原生侧暂存的分享文本；重入时直接返回。
  Future<void> consumeNow() async {
    if (_consuming) return;
    _consuming = true;
    try {
      final text = await consume();
      if (text != null && text.isNotEmpty) onSaved(text);
    } catch (e) {
      debugPrint('读取分享文本失败：$e');
    } finally {
      _consuming = false;
    }
  }
}

/// 在当前/下一帧结束后弹出「已存入收集箱」提示。
///
/// 冷启动时首次消费可能早于首页 Scaffold 挂载：此刻 `GlobalKey.currentContext` 还是 null，
/// 直接弹会被静默丢掉。推迟到帧结束后再取 context / ScaffoldMessenger 即可稳定显示；
/// 热启动时同样生效（只是晚一帧）。
void showSharedSavedHintAfterFrame(GlobalKey<ScaffoldState> scaffoldKey) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final ctx = scaffoldKey.currentContext;
    if (ctx == null) return;
    ScaffoldMessenger.maybeOf(
      ctx,
    )?.showSnackBar(const SnackBar(content: Text('已存入收集箱')));
  });
  WidgetsBinding.instance.scheduleFrame();
}
