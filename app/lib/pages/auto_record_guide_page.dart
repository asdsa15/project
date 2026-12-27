// 自动记账权限引导页 + 可复用健康横幅（v1.6）。
//
// - [AutoRecordGuidePage]：四步状态向导（通知使用权 → 电池优化白名单 → 自启动/后台运行 → 最近捕获健康），
//   每步有状态、说明、操作按钮；回到前台自动刷新；只用 SnackBar 提示，不弹窗骚扰。
// - [AutoRecordHealthBanner]：可嵌入记账页/自动记账入口的 primaryContainer 风格提醒横幅，
//   仅在「通知使用权未开启 / 尚未捕获 / 超过 24 小时无捕获」时出现，可关闭且不阻塞操作。
//   其中「超过 24 小时无捕获」只表示近期没有新捕获，不等于掉线或权限异常。
//
// 所有原生调用都经 [CaptureHealthService]；测试可注入 Fake 或 mock MethodChannel。

import 'dart:async';

import 'package:flutter/material.dart';

import 'reconcile_page.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_state.dart';
import '../services/auto_record_status.dart';
import '../services/capture_health.dart';
import '../services/native_bridge.dart';
import '../services/payment_inbox_service.dart'
    show maskPaymentSummary, paymentReviewIdOf;
import '../theme/tokens.dart';
import '../widgets/common/app_card.dart';
import 'life_planner/bill_import_page.dart';

/// 横幅关闭状态的持久化：只记录被关闭时的原因签名（如 `notificationOff`），
/// 健康原因变化后会重新出现；插件不可用（如测试环境）时静默忽略。
class AutoRecordBannerStore {
  const AutoRecordBannerStore();

  static const String prefsKey = 'auto_record_health_banner_dismissed';

  Future<String?> readDismissed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(prefsKey);
    } catch (_) {
      return null;
    }
  }

  Future<void> writeDismissed(String signature) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, signature);
    } catch (_) {
      // 只影响下次进入时是否再次显示，不向上抛。
    }
  }
}

// ===========================================================================
// 健康横幅
// ===========================================================================

/// 自动记账健康提醒横幅（primaryContainer 风格、可关闭、不阻塞）。
///
/// 展示条件见 [autoRecordBannerReason]：原生数据可用且（通知使用权未开启 / 尚未捕获 / 超过 24h 无捕获）。
/// 超过 24h 无捕获只提示「近期暂无新捕获」，不宣称掉线；只有权限 / 监听中断等明确信号才视为异常。
/// 点击操作按钮默认进入 [AutoRecordGuidePage]；回到前台自动重新检测。
class AutoRecordHealthBanner extends StatefulWidget {
  const AutoRecordHealthBanner({
    super.key,
    this.service,
    this.now,
    this.store,
    this.onOpenGuide,
    this.onManualAdd,
    this.onImportBills,
  });

  /// 健康检查服务；缺省使用真实 MethodChannel。
  final CaptureHealthService? service;

  /// 时钟注入（测试用）。
  final DateTime Function()? now;

  /// 关闭状态存储；缺省使用 SharedPreferences。
  final AutoRecordBannerStore? store;

  /// 覆盖点击后的导航行为（默认打开引导页）；测试可注入。
  final void Function(BuildContext context)? onOpenGuide;

  /// v2.5.9：中断补录卡片「手动补一笔」动作。
  final VoidCallback? onManualAdd;

  /// v2.5.9：中断补录卡片「导入账单对账」动作。
  final VoidCallback? onImportBills;

  @override
  State<AutoRecordHealthBanner> createState() => _AutoRecordHealthBannerState();
}

class _AutoRecordHealthBannerState extends State<AutoRecordHealthBanner>
    with WidgetsBindingObserver {
  late final CaptureHealthService _service =
      widget.service ?? CaptureHealthService();
  late final AutoRecordBannerStore _store =
      widget.store ?? const AutoRecordBannerStore();

  CaptureHealth? _health;
  String? _dismissed;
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
    String? dismissed;
    try {
      dismissed = await _store.readDismissed();
    } catch (_) {
      dismissed = null;
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _health = health;
      _dismissed = dismissed;
    });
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

  void _dismiss(String signature) {
    setState(() => _dismissed = signature);
    unawaited(_store.writeDismissed(signature));
  }

  bool _outageDismissedLocal = false;

  Future<void> _ackOutage() async {
    setState(() => _outageDismissedLocal = true);
    await NativeBridge.ackCaptureOutage();
  }

  @override
  Widget build(BuildContext context) {
    final health = _health;
    if (health == null) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;

    // v2.5.9：检测到服务中断（过夜被杀 / 断连 >= 2h），优先展示醒目漏记补录卡片，绝不装没事！
    if (health.hasUnackedOutage && !_outageDismissedLocal) {
      return Container(
        key: const ValueKey('auto_record_outage_card'),
        margin: const EdgeInsets.only(bottom: kGapCard),
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
        decoration: BoxDecoration(
          color: cs.errorContainer.withValues(alpha: 0.9),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: cs.error.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: cs.error, size: 20),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '自动记账曾中断，可能存在漏记',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: cs.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              health.outageSummaryText,
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: cs.onErrorContainer.withValues(alpha: 0.9),
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (widget.onManualAdd != null)
                  FilledButton.tonalIcon(
                    key: const ValueKey('outage_manual_add_btn'),
                    onPressed: widget.onManualAdd,
                    icon: const Icon(Icons.edit_note_rounded, size: 16),
                    label: const Text('手动补一笔', style: TextStyle(fontSize: 12)),
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                if (widget.onImportBills != null)
                  OutlinedButton.icon(
                    key: const ValueKey('outage_import_bill_btn'),
                    onPressed: widget.onImportBills,
                    icon: const Icon(Icons.picture_as_pdf_outlined, size: 16),
                    label: const Text('导入账单对账', style: TextStyle(fontSize: 12)),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                TextButton(
                  key: const ValueKey('outage_ack_btn'),
                  onPressed: _ackOutage,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: const Text('已核对', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final now = widget.now?.call() ?? DateTime.now();
    final reason = autoRecordBannerReason(health, now: now);
    if (reason == AutoRecordBannerReason.none) return const SizedBox.shrink();
    if (_dismissed == reason.name) return const SizedBox.shrink();

    final textTheme = Theme.of(context).textTheme;
    final copy = _bannerCopy(reason);
    final fg = cs.onPrimaryContainer;

    return Container(
      key: const ValueKey('auto_record_health_banner'),
      margin: const EdgeInsets.only(bottom: kGapCard),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(copy.icon, size: 20, color: fg),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(
                    copy.title,
                    style: textTheme.titleSmall?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('auto_record_banner_dismiss'),
                tooltip: '关闭提醒',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                icon: Icon(Icons.close, size: 18, color: fg),
                onPressed: () => _dismiss(reason.name),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 28, right: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  copy.message,
                  style: textTheme.bodySmall?.copyWith(color: fg, height: 1.4),
                ),
                const SizedBox(height: 2),
                TextButton.icon(
                  key: const ValueKey('auto_record_banner_action'),
                  style: TextButton.styleFrom(
                    foregroundColor: fg,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 34),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: _openGuide,
                  iconAlignment: IconAlignment.end,
                  icon: const Icon(Icons.chevron_right, size: 18),
                  label: Text(copy.action),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

({String title, String message, String action, IconData icon}) _bannerCopy(
  AutoRecordBannerReason reason,
) {
  switch (reason) {
    case AutoRecordBannerReason.notificationOff:
      return (
        title: '自动记账未开启',
        message: '开启通知使用权后，微信 / 支付宝支付通知可在本机自动识别金额与方向。',
        action: '去开启',
        icon: Icons.notifications_off_outlined,
      );
    case AutoRecordBannerReason.waitingFirstCapture:
      return (
        title: '自动记账已开启，等待第一条支付通知',
        message: '完成一笔支付后回到这里，会自动更新最近捕获时间。',
        action: '去验证',
        icon: Icons.notifications_active_outlined,
      );
    case AutoRecordBannerReason.stale:
      return (
        title: '自动记账已开启，近期暂无新捕获',
        message: '不等于掉线：若这 24 小时没有用微信 / 支付宝 / 银行支付，可能只是没有支付通知。若近期确有支付却未捕获，再检查电池优化白名单与自启动设置。',
        action: '查看保活设置',
        icon: Icons.battery_alert_outlined,
      );
    case AutoRecordBannerReason.none:
      return (title: '', message: '', action: '', icon: Icons.info_outline);
  }
}

// ===========================================================================
// 引导页
// ===========================================================================

/// 自动记账权限引导页：四步状态向导 + 整体状态总结。
///
/// 进入时、下拉刷新、点右上角刷新、以及从系统设置返回（生命周期 resumed）时自动重检；
/// 不弹任何对话框，跳转失败只用 SnackBar 提示。
class AutoRecordGuidePage extends StatefulWidget {
  const AutoRecordGuidePage({super.key, this.service, this.now, this.state});

  /// 健康检查服务；缺省使用真实 MethodChannel。
  final CaptureHealthService? service;

  /// 时钟注入（测试用）。
  final DateTime Function()? now;

  /// v2.2 P1：记账状态（可选）；提供后展示「最近自动记账核验」列表，
  /// 缺省读取 [AppState.activeInstance]，不可用时仅隐藏该区块。
  final AppState? state;

  @override
  State<AutoRecordGuidePage> createState() => _AutoRecordGuidePageState();
}

class _AutoRecordGuidePageState extends State<AutoRecordGuidePage>
    with WidgetsBindingObserver {
  late final CaptureHealthService _service =
      widget.service ?? CaptureHealthService();
  AppState? _state;

  CaptureHealth? _health;
  bool _loading = true;
  bool _opening = false;
  bool _retryingOutbox = false;
  int _loadSeq = 0;

  DateTime _now() => widget.now?.call() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _state = widget.state ?? AppState.activeInstance;
    _state?.addListener(_onAppStateChanged);
    // 离线写队列是独立的 ChangeNotifier，不经过 AppState.notifyListeners，
    // 单独订阅才能在补导 / 同步后刷新「待上传」。
    _state?.outbox.addListener(_onAppStateChanged);
    unawaited(_load());
  }

  void _onAppStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _state?.removeListener(_onAppStateChanged);
    _state?.outbox.removeListener(_onAppStateChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_load());
  }

  /// 读取健康状态；并发调用以序号丢弃过期结果。失败时回退到安全默认值。
  Future<void> _load() async {
    final seq = ++_loadSeq;
    CaptureHealth health;
    try {
      health = await _service.fetch();
    } catch (_) {
      health = CaptureHealth.unavailable();
    }
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _health = health;
      _loading = false;
    });
  }

  /// 跳转系统设置；返回 false 或抛异常时只用 SnackBar 提示，不弹窗、不崩溃。
  Future<void> _openSetting(
    Future<bool> Function() open,
    String manualHint,
  ) async {
    if (_opening) return;
    _opening = true;
    bool ok;
    try {
      ok = await open();
    } catch (_) {
      ok = false;
    } finally {
      _opening = false;
    }
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('无法自动打开系统设置，请手动前往系统设置：$manualHint')),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final firstLoading = _health == null && _loading;
    return Scaffold(
      appBar: AppBar(
        title: const Text('自动记账健康'),
        actions: [
          if (_state != null)
            IconButton(
              tooltip: '待核对',
              icon: const Icon(Icons.fact_check_outlined, size: 21),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => ReconcilePage(state: _state!),
                ),
              ),
            ),
          IconButton(
            key: const ValueKey('guide_refresh'),
            tooltip: '重新检测',
            icon: const Icon(Icons.refresh),
            onPressed: () => unawaited(_load()),
          ),
        ],
      ),
      body: firstLoading
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在检测自动记账状态…'),
                ],
              ),
            )
          : RefreshIndicator(onRefresh: _load, child: _buildContent(context)),
    );
  }

  Widget _buildContent(BuildContext context) {
    final health = _health ?? CaptureHealth.unavailable();
    final now = _now();
    // 固定 4 步的短内容：用 SingleChildScrollView + Column，保证四步始终在树中
    //（无懒加载），下拉刷新与 ensureVisible 都可用。
    return SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(kGapPage, kGapCard, kGapPage, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSummary(context, health, now),
          _buildStatusOverview(context, health, now),
          const SizedBox(height: 2),
          _buildPrivacyNote(context),
          if (_state != null) ...[
            const SizedBox(height: 10),
            _buildRecentReviews(context, _state!),
          ],
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 8),
            child: Text(
              '按顺序完成下面 4 步',
              style: Theme.of(context).textTheme.titleSmall
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
          _buildNotificationStep(context, health),
          _buildBatteryStep(context, health),
          _buildAutostartStep(context, health),
          _buildCaptureStep(context, health, now),
          if (health.available) ...[
            const SizedBox(height: 8),
            _buildRecentDiagCard(context, health),
          ],
          const SizedBox(height: 4),
          _buildFooter(context),
        ],
      ),
    );
  }

  // ---- 整体状态总结 -------------------------------------------------------

  Widget _buildSummary(
    BuildContext context,
    CaptureHealth health,
    DateTime now,
  ) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final overall = autoRecordOverall(health, now: now);
    final copy = _overallCopy(overall, health, now);

    final Color? background = switch (overall) {
      AutoRecordOverall.healthy ||
      AutoRecordOverall.waitingFirstCapture ||
      AutoRecordOverall.needsKeepAlive => cs.primaryContainer,
      AutoRecordOverall.stale => cs.surfaceContainerHighest.withValues(
        alpha: 0.6,
      ),
      _ => null,
    };
    final Color foreground = switch (overall) {
      AutoRecordOverall.healthy ||
      AutoRecordOverall.waitingFirstCapture ||
      AutoRecordOverall.needsKeepAlive => cs.onPrimaryContainer,
      _ => cs.onSurface,
    };
    final Color iconColor = switch (overall) {
      AutoRecordOverall.healthy ||
      AutoRecordOverall.waitingFirstCapture ||
      AutoRecordOverall.needsKeepAlive => cs.onPrimaryContainer,
      AutoRecordOverall.notificationOff => cs.error,
      _ => cs.onSurfaceVariant,
    };

    return AppCard(
      key: const ValueKey('guide_summary'),
      color: background,
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(copy.icon, size: 26, color: iconColor),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  copy.title,
                  style: textTheme.titleMedium?.copyWith(
                    color: foreground,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  copy.subtitle,
                  style: textTheme.bodySmall?.copyWith(
                    color: foreground,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---- 记账可靠性 · 状态速览 A/B ------------------------------------------

  /// 四项本机事实：通知权限 / 最近捕获 / 待上传 / 最近成功同步。
  /// 均为只读投影，不依赖 AI 服务；长时间没有捕获不会显示成「掉线」或异常色。
  Widget _buildStatusOverview(
    BuildContext context,
    CaptureHealth health,
    DateTime now,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final state = _state;
    final status = projectAutoRecordStatus(
      health: health,
      now: now,
      pendingOutboxCount: state?.pendingOutboxCount ?? 0,
      failedOutboxCount: state?.failedOutboxCount ?? 0,
      lastSyncedAt: state?.lastSyncedAt,
      lastSyncTime: state?.lastSyncTime,
      hasLocalState: state != null,
    );
    final primaryAction = autoRecordPrimaryAction(status);
    final permissionOff = health.available && !health.notificationAccess;
    final failedUpload = state?.failedOutboxCount ?? 0;
    return AppCard(
      key: const ValueKey('guide_status_overview'),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.fact_check_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '记账状态',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '四项事实分开显示；本机状态独立读取，不依赖 AI 服务。',
            style: tt.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          if (status.explicitIssue != null) ...[
            const SizedBox(height: 10),
            Container(
              key: const ValueKey('auto_record_status_issue'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(kRadiusControl),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.error_outline,
                    size: 18,
                    color: cs.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      status.explicitIssue!,
                      style: tt.bodySmall?.copyWith(
                        color: cs.onErrorContainer,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          for (var i = 0; i < status.facts.length; i++) ...[
            if (i > 0)
              Divider(
                height: 16,
                color: cs.outlineVariant.withValues(alpha: 0.6),
              ),
            _buildStatusFact(context, status.facts[i]),
          ],
          const SizedBox(height: 8),
          if (failedUpload > 0) ...[
            Container(
              key: const ValueKey('auto_record_status_upload_issue'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(kRadiusControl),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.cloud_off_outlined,
                    size: 18,
                    color: cs.onErrorContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '有 $failedUpload 笔上传失败，可重试或稍后再试；'
                      '仅统计离线写队列，不含本机待核验账单。',
                      style: tt.bodySmall?.copyWith(
                        color: cs.onErrorContainer,
                        height: 1.4,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          // 按状态给不同的直达操作：权限关闭 → 去授权；上传失败 → 重试；
          // 尚未捕获 / 近期无捕获 → 主推补导账单。补导入口始终可达。
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (permissionOff)
                FilledButton.icon(
                  key: const ValueKey('auto_record_authorize_btn'),
                  onPressed: () => unawaited(
                    _openSetting(_service.openNotificationSettings, '通知使用权'),
                  ),
                  icon: const Icon(
                    Icons.notifications_active_outlined,
                    size: 18,
                  ),
                  label: const Text('去授权通知'),
                ),
              if (failedUpload > 0)
                FilledButton.icon(
                  key: const ValueKey('auto_record_retry_upload_btn'),
                  onPressed: _retryingOutbox
                      ? null
                      : () => unawaited(_retryOutboxUpload()),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(_retryingOutbox ? '正在重试…' : '重试上传'),
                ),
              if (primaryAction == AutoRecordStatusAction.importBills)
                FilledButton.icon(
                  key: const ValueKey('auto_record_import_bills_btn'),
                  onPressed: () => unawaited(_openBillImport()),
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: const Text('补导账单'),
                )
              else
                FilledButton.tonalIcon(
                  key: const ValueKey('auto_record_import_bills_btn'),
                  onPressed: () => unawaited(_openBillImport()),
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: const Text('补导账单'),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '没有捕获到或漏记的支付，可用微信 / 支付宝 / 银行账单文件补导，确认后才入账。',
            style: tt.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusFact(BuildContext context, AutoRecordStatusFact fact) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final valueColor = fact.tone == AutoRecordFactTone.warn
        ? cs.error
        : cs.onSurface;
    return Padding(
      key: ValueKey('auto_record_status_${fact.key}'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            fact.label,
            style: tt.labelMedium?.copyWith(
              color: cs.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            fact.value,
            key: ValueKey('auto_record_status_${fact.key}_value'),
            style: tt.titleSmall?.copyWith(
              color: valueColor,
              fontWeight: FontWeight.w700,
              height: 1.3,
            ),
          ),
          if (fact.detail.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              fact.detail,
              key: ValueKey('auto_record_status_${fact.key}_detail'),
              style: tt.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 「补导账单」始终可达：即使从未捕获、通知权限未开启或 AI 服务关闭，
  /// 也直接进入现有手动补导页面。未登录时只提示，不崩溃。
  Future<void> _openBillImport() async {
    final state = _state ?? AppState.activeInstance;
    if (!mounted) return;
    if (state == null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('暂时无法打开账单补导，请先完成登录后重试')));
      return;
    }
    await Navigator.push<void>(
      context,
      MaterialPageRoute<void>(builder: (_) => BillImportPage(state: state)),
    );
    if (mounted) unawaited(_load());
  }

  /// 从状态卡直接重试离线写队列里失败 / 待上传的条目，并给出剩余数量。
  Future<void> _retryOutboxUpload() async {
    final state = _state;
    if (state == null || _retryingOutbox) {
      if (state == null && mounted) {
        _snack('本机离线队列暂不可用，请先完成登录后重试');
      }
      return;
    }
    setState(() => _retryingOutbox = true);
    try {
      final res = await state.flushOutbox(includeFailed: true);
      if (!mounted) return;
      final left = res.pendingRemaining + res.failedRemaining;
      _snack(left == 0 ? '离线队列已全部上传' : '已重试，仍有 $left 笔待上传或失败');
    } catch (_) {
      if (mounted) _snack('重试未完成，请检查网络后再试');
    } finally {
      if (mounted) {
        setState(() => _retryingOutbox = false);
        unawaited(_load());
      }
    }
  }

  ({String title, String subtitle, IconData icon}) _overallCopy(
    AutoRecordOverall overall,
    CaptureHealth health,
    DateTime now,
  ) {
    switch (overall) {
      case AutoRecordOverall.unavailable:
        return (
          title: '暂时无法读取自动记账状态',
          subtitle: '当前设备可能不是 Android，或原生能力暂不可用。仍可点下方按钮手动前往系统设置检查。',
          icon: Icons.help_outline,
        );
      case AutoRecordOverall.notificationOff:
        return (
          title: '自动记账未开启',
          subtitle: '开启「通知使用权」后，微信 / 支付宝 / 银行短信的支付通知才能在本机被识别。',
          icon: Icons.notifications_off_outlined,
        );
      case AutoRecordOverall.needsKeepAlive:
        final last = health.lastEventAt;
        return (
          title: last == null ? '已开启通知使用权，建议完成保活设置' : '自动记账已开启，建议完成保活设置',
          subtitle: last == null
              ? '继续完成电池优化白名单与自启动设置，再付款验证第一条捕获。'
              : '最近一次捕获在${formatCaptureAge(last, now)}；加入电池优化白名单可减少被系统限制的概率。',
          icon: Icons.shield_outlined,
        );
      case AutoRecordOverall.waitingFirstCapture:
        return (
          title: '已开启，等待第一条支付通知',
          subtitle: '权限已就绪。完成一笔支付后回到本页，会自动刷新捕获状态。',
          icon: Icons.hourglass_empty_rounded,
        );
      case AutoRecordOverall.stale:
        return (
          title: '已开启，超过 24 小时暂无新捕获',
          subtitle: '这不等于掉线：若近期没有用微信 / 支付宝 / 银行支付，可能只是没有支付通知。若期间确实付过款却未捕获，再检查电池优化白名单与自启动 / 后台运行设置。',
          icon: Icons.hourglass_bottom_rounded,
        );
      case AutoRecordOverall.healthy:
        return (
          title: '自动记账运行正常',
          subtitle:
              '最近一次捕获：${formatCaptureAge(health.lastEventAt, now)}（${formatCaptureTime(health.lastEventAt)}）。',
          icon: Icons.verified_outlined,
        );
    }
  }

  Widget _buildPrivacyNote(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const ValueKey('guide_privacy'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(kRadiusControl),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.lock_outline,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '隐私承诺：支付通知只在本机解析金额、方向和时间，不保存也不上传通知原文；识别结果由你确认后才入账。',
              style: textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ---- 最近自动记账核验（v2.2 P1） -------------------------------------------

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _confirmPendingTx(AppState s, Map<String, dynamic> tx) async {
    try {
      await s.confirmTransaction(tx);
      _snack('已确认入账');
    } catch (e) {
      _snack('确认失败：$e');
    }
  }

  Future<void> _markTxNotBill(AppState s, Map<String, dynamic> tx) async {
    try {
      await s.rejectTransactionAsBill(tx);
      _snack('已标记为不是账单，后续同类通知不再入账');
    } catch (e) {
      _snack('操作失败：$e');
    }
  }

  Future<void> _markReviewNotBill(
    AppState s,
    String id,
    Map<String, dynamic> review,
  ) async {
    try {
      await s.rejectPaymentReviewAsBill(id, review: review);
      _snack('已忽略并拉黑该来源，后续同类通知不再入账');
    } catch (e) {
      _snack('操作失败：$e');
    }
  }

  /// v2.2 P1：展示待核验的自动记账（pending 交易 + 本机待核对通知），
  /// 提供「这不是账单」误判标记入口；不改变任何自动确认范围。
  Widget _buildRecentReviews(BuildContext context, AppState s) {
    final cs = Theme.of(context).colorScheme;
    final pendingTx = s.pendingTransactions;
    final reviews = s.paymentReviews;
    final total = pendingTx.length + reviews.length;
    final shownTx = pendingTx.take(5).toList();
    final shownReviews = reviews.take(5).toList();
    final remaining = total - shownTx.length - shownReviews.length;
    return AppCard(
      key: const ValueKey('guide_recent_reviews'),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.fact_check_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '最近自动记账核验',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurface,
                  ),
                ),
              ),
              Text(
                '$total 笔待核验',
                key: const ValueKey('guide_recent_reviews_count'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '识别结果需人工确认后才入账；误判可点「这不是账单」，后续同类通知不再入账（自动确认规则保持不变）。',
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          if (total == 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                '暂无待核验的自动记账',
                key: const ValueKey('guide_recent_reviews_empty'),
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              ),
            )
          else ...[
            for (final tx in shownTx) _buildPendingTxReviewRow(context, s, tx),
            for (final r in shownReviews) _buildLocalReviewRow(context, s, r),
            if (remaining > 0)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '另有 $remaining 笔未显示，可在记账页「待核对」中查看。',
                  key: const ValueKey('guide_recent_reviews_more'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildPendingTxReviewRow(
    BuildContext context,
    AppState s,
    Map<String, dynamic> tx,
  ) {
    final cs = Theme.of(context).colorScheme;
    final id = tx['id']?.toString() ?? '';
    final amount = (tx['amount'] as num?)?.toDouble() ?? 0;
    final category = (tx['category'] ?? '').toString().trim();
    final note = (tx['note'] ?? '').toString().trim();
    final title = note.isNotEmpty
        ? note
        : (category.isNotEmpty ? category : '自动记账');
    return Padding(
      key: ValueKey('guide_recent_tx_$id'),
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$title · ¥${amount.toStringAsFixed(2)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '待确认自动记账${category.isNotEmpty ? ' · $category' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          TextButton(
            key: ValueKey('guide_not_bill_tx_$id'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: id.isEmpty
                ? null
                : () => unawaited(_markTxNotBill(s, tx)),
            child: const Text('非账单'),
          ),
          FilledButton.tonal(
            key: ValueKey('guide_confirm_tx_$id'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: id.isEmpty
                ? null
                : () => unawaited(_confirmPendingTx(s, tx)),
            child: const Text('确认'),
          ),
        ],
      ),
    );
  }

  Widget _buildLocalReviewRow(
    BuildContext context,
    AppState s,
    Map<String, dynamic> r,
  ) {
    final cs = Theme.of(context).colorScheme;
    final id = paymentReviewIdOf(r);
    final rawTitle = (r['title'] ?? '').toString().trim();
    final summary = maskPaymentSummary(r['raw_summary'] ?? r['summary']);
    final title = rawTitle.isNotEmpty
        ? rawTitle
        : (summary.isNotEmpty ? summary : '本机通知');
    return Padding(
      key: ValueKey('guide_recent_review_$id'),
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '本机通知待核对${summary.isNotEmpty ? ' · $summary' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          TextButton(
            key: ValueKey('guide_not_bill_review_$id'),
            onPressed: id.isEmpty
                ? null
                : () => unawaited(_markReviewNotBill(s, id, r)),
            child: const Text('这不是账单'),
          ),
        ],
      ),
    );
  }

  // ---- 四步 ---------------------------------------------------------------

  Widget _buildNotificationStep(BuildContext context, CaptureHealth health) {
    final bool enabled = health.available && health.notificationAccess;
    final String status;
    final _PillTone tone;
    final String description;
    if (!health.available) {
      status = '无法读取';
      tone = _PillTone.neutral;
      description = '暂时无法确认通知使用权状态，可点下方按钮前往系统设置手动检查。';
    } else if (enabled) {
      status = '已开启';
      tone = _PillTone.ok;
      description = 'LifeOS 已获得通知使用权，可以读取微信、支付宝、银行等支付通知，并在本机解析金额、方向和时间。';
    } else {
      status = '未开启';
      tone = _PillTone.warn;
      description = '系统目前没有允许 LifeOS 读取通知。没有这项权限，自动记账不会捕获任何支付通知。点「去设置」后，在列表里找到 LifeOS 并允许通知使用权。';
    }
    return _StepCard(
      key: const ValueKey('guide_step_notification'),
      index: 1,
      icon: Icons.notifications_outlined,
      title: '通知使用权',
      statusLabel: status,
      tone: tone,
      description: description,
      actionKey: const ValueKey('guide_action_notification'),
      actionLabel: '去设置',
      onAction: () =>
          unawaited(_openSetting(_service.openNotificationSettings, '通知使用权')),
    );
  }

  Widget _buildBatteryStep(BuildContext context, CaptureHealth health) {
    final bool supported =
        health.available && health.batteryOptimizationSupported;
    final String status;
    final _PillTone tone;
    final String description;
    if (!health.available) {
      status = '无法读取';
      tone = _PillTone.neutral;
      description = '暂时无法确认电池优化白名单状态，可点下方按钮前往系统设置手动检查。';
    } else if (!health.batteryOptimizationSupported) {
      status = '无需设置';
      tone = _PillTone.ok;
      description = '当前系统版本没有电池优化限制，无需额外设置。';
    } else if (health.batteryOptimizationIgnored) {
      status = '已加入白名单';
      tone = _PillTone.ok;
      description = 'LifeOS 已加入电池优化白名单，系统不会在后台轻易冻结自动记账服务。';
    } else {
      status = '未加入白名单';
      tone = _PillTone.warn;
      description = '未加入白名单时，系统省电策略可能在后台停止监听，导致漏记支付通知。点「去设置」后选择「允许」或「不限制」；若未弹出系统请求，会在电池优化列表中手动找到 LifeOS。';
    }
    return _StepCard(
      key: const ValueKey('guide_step_battery'),
      index: 2,
      icon: Icons.battery_charging_full_outlined,
      title: '电池优化白名单',
      statusLabel: status,
      tone: tone,
      description: description,
      actionKey: const ValueKey('guide_action_battery'),
      actionLabel: '去设置',
      onAction: supported
          ? () => unawaited(
              _openSetting(_service.openBatteryOptimizationSettings, '电池优化白名单'),
            )
          : null,
    );
  }

  Widget _buildAutostartStep(BuildContext context, CaptureHealth health) {
    // 系统没有查询自启动状态的公开 API：不假装能判断，始终提示用户手动确认。
    return _StepCard(
      key: const ValueKey('guide_step_autostart'),
      index: 3,
      icon: Icons.restart_alt_outlined,
      title: '自启动 / 后台运行',
      statusLabel: '需手动确认',
      tone: _PillTone.neutral,
      description:
          '${autostartGuidance(health.manufacturer)}\n系统没有检测自启动状态的接口，完成设置后请以「最近捕获」是否持续更新为准。',
      actionKey: const ValueKey('guide_action_autostart'),
      actionLabel: '去设置',
      onAction: () =>
          unawaited(_openSetting(_service.openAutoStartSettings, '自启动 / 后台运行')),
    );
  }

  Widget _buildCaptureStep(
    BuildContext context,
    CaptureHealth health,
    DateTime now,
  ) {
    final freshness = captureFreshness(health, now: now);
    final String status;
    final _PillTone tone;
    final String description;
    switch (freshness) {
      case CaptureFreshness.unknown:
        status = '无法读取';
        tone = _PillTone.neutral;
        description = '暂时无法读取捕获状态，请确认设备为 Android 且 LifeOS 已更新到最新版本后重新检测。';
      case CaptureFreshness.never:
        status = '尚未捕获';
        tone = _PillTone.neutral;
        description =
            '还没有捕获到支付通知。请先完成前三步，再用微信 / 支付宝 / 银行完成一笔真实支付（或收到一条支付短信），然后回到本页重新检测。';
      case CaptureFreshness.fresh:
        final age = formatCaptureAge(health.lastEventAt, now);
        status = '已捕获';
        tone = _PillTone.ok;
        description =
            '最近一次捕获：$age（${formatCaptureTime(health.lastEventAt)}）。自动记账正在正常接收支付通知。';
      case CaptureFreshness.stale:
        final age = formatCaptureAge(health.lastEventAt, now);
        status = '近期暂无新捕获';
        tone = _PillTone.neutral;
        description =
            '最近一次捕获是 $age（${formatCaptureTime(health.lastEventAt)}），已超过 24 小时没有新的捕获。这不等于掉线：若近期没有用微信 / 支付宝 / 银行支付，可能只是没有支付通知；若期间确实付过款却未捕获，再检查第 2、3 步的保活设置。';
    }
    final pendingNote = health.available
        ? '\n本机待确认 ${health.pendingPaymentCount} 笔，待人工核对 ${health.pendingReviewCount} 笔。'
        : '';
    return _StepCard(
      key: const ValueKey('guide_step_capture'),
      index: 4,
      icon: Icons.monitor_heart_outlined,
      title: '最近捕获健康',
      statusLabel: status,
      tone: tone,
      description: '$description$pendingNote',
      actionKey: const ValueKey('guide_action_capture'),
      actionLabel: '重新检测',
      actionIcon: Icons.refresh,
      onAction: () => unawaited(_load()),
    );
  }

  Widget _buildRecentDiagCard(BuildContext context, CaptureHealth health) {
    final cs = Theme.of(context).colorScheme;
    final items = health.recentDiag.reversed.toList(growable: false);
    String fmtTs(dynamic raw) {
      final ms = raw is num
          ? raw.toInt()
          : int.tryParse(raw?.toString() ?? '') ?? 0;
      if (ms <= 0) return '--:--';
      final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
      String p2(int n) => n.toString().padLeft(2, '0');
      return '${dt.month}/${dt.day} ${p2(dt.hour)}:${p2(dt.minute)}';
    }

    String outcomeLabel(String raw) => switch (raw) {
      'captured' => '已入待确认',
      'event' => '已入支付事件',
      'review' => '转人工核对',
      'dedup' => '重复跳过',
      'ignored' => '非支付忽略',
      'empty' => '内容为空',
      _ => raw.isEmpty ? '已记录' : raw,
    };

    return AppCard(
      key: const ValueKey('guide_recent_diag'),
      padding: EdgeInsets.zero,
      child: ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
        leading: Icon(Icons.bug_report_outlined, size: 19, color: cs.primary),
        title: const Text(
          '最近捕获诊断日志（脱敏）',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
        ),
        subtitle: Text(
          items.isEmpty ? '暂无记录' : '最近 ${items.length} 条微信/支付宝/银行通道通知处理结果',
          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
        ),
        children: items.isEmpty
            ? [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '收到支付通道通知后，这里会记录每条通知是被捕获、去重、转核对还是被忽略，方便排查漏记原因。',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
              ]
            : [
                for (final item in items)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 72,
                          child: Text(
                            fmtTs(item['ts']),
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${item['channel'] ?? ''} · ${outcomeLabel((item['outcome'] ?? '').toString())}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if ((item['summary'] ?? '')
                                  .toString()
                                  .trim()
                                  .isNotEmpty)
                                Text(
                                  item['summary'].toString(),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
      ),
    );
  }

  Widget _buildFooter(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: const ValueKey('guide_footer'),
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
      child: Text(
        '说明：Android 没有查询自启动状态的公开接口，第 3 步需要你手动确认。不同品牌系统的设置入口和名称可能略有差异；从系统设置返回 LifeOS 时，本页会自动重新检测，也可以随时下拉刷新。',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: cs.onSurfaceVariant, height: 1.5),
      ),
    );
  }
}

// ===========================================================================
// 小组件
// ===========================================================================

enum _PillTone { ok, warn, neutral }

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, required this.tone});

  final String label;
  final _PillTone tone;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final dark = cs.brightness == Brightness.dark;
    final Color fg;
    final Color bg;
    switch (tone) {
      case _PillTone.ok:
        fg = dark ? const Color(0xFF4ADE80) : kSuccess;
        bg = fg.withValues(alpha: 0.14);
      case _PillTone.warn:
        fg = dark ? const Color(0xFFFBBF24) : kWarning;
        bg = fg.withValues(alpha: 0.14);
      case _PillTone.neutral:
        fg = cs.onSurfaceVariant;
        bg = cs.surfaceContainerHighest;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: fg, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({
    super.key,
    required this.index,
    required this.icon,
    required this.title,
    required this.statusLabel,
    required this.tone,
    required this.description,
    required this.actionKey,
    required this.actionLabel,
    required this.onAction,
    this.actionIcon = Icons.open_in_new,
  });

  final int index;
  final IconData icon;
  final String title;
  final String statusLabel;
  final _PillTone tone;
  final String description;
  final Key actionKey;
  final String actionLabel;
  final VoidCallback? onAction;
  final IconData actionIcon;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  shape: BoxShape.circle,
                ),
                child: Text(
                  '$index',
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Icon(icon, size: 20, color: cs.onSurfaceVariant),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        title,
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    _StatusPill(label: statusLabel, tone: tone),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            description,
            style: textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              key: actionKey,
              onPressed: onAction,
              icon: Icon(actionIcon, size: 18),
              label: Text(actionLabel),
            ),
          ),
        ],
      ),
    );
  }
}
