import 'dart:async';

import 'package:flutter/material.dart';

import '../pages/auto_record_guide_page.dart';
import '../services/capture_health.dart';

/// v2.3：记账常驻操作（记一笔 / 待核对 / 工具）下方的自动记账引导入口。
///
/// 文案与状态一一对应，复用现有四步引导页 [AutoRecordGuidePage]：
/// - 未开启通知使用权：`开启自动记账`
/// - 已开启但建议保活：`建议完成保活设置 · 查看`
/// - 已开启但尚未捕获 / 超过 24 小时暂无新捕获：`等待首条捕获 · 查看` / `近期暂无新捕获 · 查看`
///   （长时间没有捕获不等于掉线，不使用「权限异常」或警示色）
/// - 正常：`自动记账正常 · 查看设置`
/// - 原生能力不可用 / 加载中：不占位（返回 [SizedBox.shrink]）。
///
/// 该入口独立于 [AutoRecordHealthBanner]：横幅被关闭后入口仍然显示，
/// 从引导页（含跳系统设置授权）返回时自动重检状态。
class AutoRecordGuideEntry extends StatefulWidget {
  const AutoRecordGuideEntry({
    super.key,
    this.service,
    this.now,
    this.onOpenGuide,
  });

  /// 健康检查服务；缺省使用真实 MethodChannel。
  final CaptureHealthService? service;

  /// 时钟注入（测试用）。
  final DateTime Function()? now;

  /// 覆盖点击后的导航行为（默认打开四步引导页）；测试可注入。
  final void Function(BuildContext context)? onOpenGuide;

  @override
  State<AutoRecordGuideEntry> createState() => _AutoRecordGuideEntryState();
}

class _AutoRecordGuideEntryState extends State<AutoRecordGuideEntry>
    with WidgetsBindingObserver {
  late final CaptureHealthService _service =
      widget.service ?? CaptureHealthService();

  CaptureHealth? _health;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_load());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 授权返回（resumed）后重新读取健康状态，文案随之更新。
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  Future<void> _load() async {
    final seq = ++_loadSeq;
    CaptureHealth health;
    try {
      health = await _service.fetch();
    } catch (_) {
      health = CaptureHealth.unavailable();
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() => _health = health);
  }

  void _openGuide() {
    final custom = widget.onOpenGuide;
    if (custom != null) {
      custom(context);
      return;
    }
    unawaited(
      Navigator.of(context)
          .push<void>(
            MaterialPageRoute<void>(
              builder: (_) =>
                  AutoRecordGuidePage(service: _service, now: widget.now),
            ),
          )
          .then((_) {
            if (mounted) unawaited(_load());
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final health = _health;
    if (health == null) return const SizedBox.shrink();
    final now = widget.now?.call() ?? DateTime.now();
    final overall = autoRecordOverall(health, now: now);
    final label = autoRecordEntryLabel(overall);
    if (label == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    // 只有明确的「未开启通知权限」才使用强调底色；「尚未捕获 / 久未捕获」保持中性，
    // 避免把没有支付通知误读成权限异常或掉线。
    final muted =
        overall == AutoRecordOverall.healthy ||
        overall == AutoRecordOverall.stale ||
        overall == AutoRecordOverall.waitingFirstCapture;
    final background = muted
        ? cs.surfaceContainerHighest.withValues(alpha: 0.6)
        : cs.secondaryContainer;
    final foreground = muted ? cs.onSurfaceVariant : cs.onSecondaryContainer;
    final icon = switch (overall) {
      AutoRecordOverall.notificationOff => Icons.notifications_off_outlined,
      AutoRecordOverall.needsKeepAlive => Icons.build_outlined,
      AutoRecordOverall.stale => Icons.hourglass_empty_rounded,
      _ => Icons.notifications_active_outlined,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        key: const ValueKey('auto_record_guide_entry'),
        color: background,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: const ValueKey('auto_record_guide_entry_button'),
          borderRadius: BorderRadius.circular(10),
          onTap: _openGuide,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(icon, size: 17, color: foreground),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    label,
                    key: const ValueKey('auto_record_guide_entry_label'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: foreground,
                    ),
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 18, color: foreground),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 自动记账常驻入口文案；`null` 表示不显示。
String? autoRecordEntryLabel(AutoRecordOverall overall) {
  switch (overall) {
    case AutoRecordOverall.notificationOff:
      return '开启自动记账';
    case AutoRecordOverall.needsKeepAlive:
      return '建议完成保活设置 · 查看';
    case AutoRecordOverall.stale:
      return '近期暂无新捕获 · 查看';
    case AutoRecordOverall.waitingFirstCapture:
      return '等待首条捕获 · 查看';
    case AutoRecordOverall.healthy:
      return '自动记账正常 · 查看设置';
    case AutoRecordOverall.unavailable:
      return null;
  }
}
