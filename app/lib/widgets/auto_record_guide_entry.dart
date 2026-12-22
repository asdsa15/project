import 'dart:async';

import 'package:flutter/material.dart';

import '../pages/auto_record_guide_page.dart';
import '../services/capture_health.dart';

/// v2.3：记账常驻操作（记一笔 / 待核对 / 工具）下方的自动记账引导入口。
///
/// 文案与状态一一对应，复用现有四步引导页 [AutoRecordGuidePage]：
/// - 未开启通知使用权：`开启自动记账`
/// - 权限/保活异常或长时间未捕获：`权限异常 · 去修复`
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
              builder: (_) => AutoRecordGuidePage(
                service: _service,
                now: widget.now,
              ),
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
    final healthy = overall == AutoRecordOverall.healthy;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        key: const ValueKey('auto_record_guide_entry'),
        color: healthy
            ? cs.surfaceContainerHighest.withValues(alpha: 0.6)
            : cs.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: const ValueKey('auto_record_guide_entry_button'),
          borderRadius: BorderRadius.circular(10),
          onTap: _openGuide,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(
                  healthy
                      ? Icons.notifications_active_outlined
                      : (overall == AutoRecordOverall.notificationOff
                          ? Icons.notifications_off_outlined
                          : Icons.build_outlined),
                  size: 17,
                  color: healthy ? cs.onSurfaceVariant : cs.onSecondaryContainer,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    label,
                    key: const ValueKey('auto_record_guide_entry_label'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: healthy ? cs.onSurfaceVariant : cs.onSecondaryContainer,
                    ),
                  ),
                ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: healthy ? cs.onSurfaceVariant : cs.onSecondaryContainer,
                ),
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
    case AutoRecordOverall.stale:
    case AutoRecordOverall.waitingFirstCapture:
      return '权限异常 · 去修复';
    case AutoRecordOverall.healthy:
      return '自动记账正常 · 查看设置';
    case AutoRecordOverall.unavailable:
      return null;
  }
}
