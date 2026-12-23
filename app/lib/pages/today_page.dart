// 首页：负责弹层动作（记一笔、添重点、作息录入、切换地区），
// 展示由 [HomeView] 负责（滚动式布局，见 widgets/home/home_view.dart）。
import 'dart:async';

import 'package:flutter/material.dart';

import '../services/announcement_service.dart';
import '../services/app_state.dart';
import '../services/elder_mode_store.dart';
import '../widgets/announcement_banner.dart';
import '../widgets/elder_home_view.dart';
import '../widgets/home/home_view.dart';
import '../widgets/region_picker_sheet.dart';

class TodayPage extends StatelessWidget {
  final AppState state;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenFamily;
  final VoidCallback onOpenDrawer;

  /// v1.8：万能拍一拍入口（可选，由 main.dart / 第二波接线 UniversalScanPage）。
  /// 不传时 HomeView 点击胶囊会弹出「万能拍一拍即将开放」占位 SnackBar。
  final VoidCallback? onUniversalScan;

  /// v1.8：问 AI 入口（可选，不传时 HomeView 自行 push AiChatPage）。
  final VoidCallback? onOpenAi;

  /// v2.0：管理员公告服务（可选；缺省使用全局 [AnnouncementService.instance]，测试可注入 MockClient）。
  final AnnouncementService? announcementService;

  const TodayPage({
    super.key,
    required this.state,
    required this.onOpenSettings,
    required this.onOpenFamily,
    required this.onOpenDrawer,
    this.onUniversalScan,
    this.onOpenAi,
    this.announcementService,
  });

  Future<void> _pickRegion(BuildContext context) async {
    // 省 → 市 → 区县 三级联动选择（含搜索、最近/常用、手动补录）；取消返回 null，不改原选择。
    final chosen = await showRegionPickerSheet(context, state.region);
    if (chosen == null) return;
    if (!context.mounted) return;
    try {
      await state.selectRegion(chosen, refreshBriefing: true);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            state.isConfigured
                ? '已切换地区为 ${state.region.label}，简报已刷新'
                : '已切换地区为 ${state.region.label}',
          ),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('地区已保存，刷新简报失败：$e')));
    }
  }

  Future<void> _showQuickAddTodo(BuildContext context) async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增今日重点待办'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入待办事项'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (ok == true && ctrl.text.trim().isNotEmpty) {
      await state.addTodo(ctrl.text, isTopFocus: true);
    }
  }

  Future<void> _showMetricDialog(BuildContext context) async {
    final sleepCtrl = TextEditingController(text: '450');
    final screenCtrl = TextEditingController(text: '240');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('手动录入昨日作息'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: sleepCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '睡眠时长（分钟，如 450 = 7.5h）',
              ),
            ),
            TextField(
              controller: screenCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '屏幕时长（分钟，如 240 = 4h）',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (ok == true) {
      final yesterday = DateTime.now()
          .subtract(const Duration(days: 1))
          .toIso8601String()
          .substring(0, 10);
      await state.saveDailyMetric(
        metricDate: yesterday,
        sleepMinutes: int.tryParse(sleepCtrl.text),
        screenMinutes: int.tryParse(screenCtrl.text),
      );
    }
  }

  Future<void> _showQuickExpenseSheet(BuildContext context) async {
    final amtCtrl = TextEditingController();
    final noteCtrl = TextEditingController();
    String category = '餐饮';

    bool income=false;
    String? error;
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            4,
            16,
            MediaQuery.of(ctx).viewInsets.bottom + 16,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SegmentedButton<bool>(segments:const [
                  ButtonSegment(value:false,label:Text('支出'),icon:Icon(Icons.north_east)),
                  ButtonSegment(value:true,label:Text('收入'),icon:Icon(Icons.south_west)),
                ],selected:{income},onSelectionChanged:(v)=>setS((){income=v.first;category=income?'工资':'餐饮';error=null;})),
                const Divider(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: amtCtrl,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: '自定义金额',
                          prefixText: '¥ ',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: noteCtrl,
                        decoration: const InputDecoration(
                          labelText: '备注',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  children: (income?['工资','奖金','兼职','利息','其他']:['餐饮', '交通', '日用', '学习', '娱乐', '其他']).map((c) {
                    return ChoiceChip(
                      label: Text(c),
                      selected: category == c,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setS(() => category = c),
                    );
                  }).toList(),
                ),
                if(error!=null)Text(error!,style:TextStyle(color:Theme.of(ctx).colorScheme.error)),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () async {
                      final amt = double.tryParse(amtCtrl.text.trim());
                      if (amt == null || !amt.isFinite || amt<.005){setS(()=>error='请填写有效金额，至少 0.01 元');return;}
                      Navigator.pop(ctx);
                      await state.addTransaction(
                        amount: amt,
                        type:income?'income':'expense',
                        category: category,
                        note: noteCtrl.text.trim(),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              '已记账：$category ${income?'+':'-'}¥${amt.toStringAsFixed(2)}',
                            ),
                          ),
                        );
                      }
                    },
                    child: Text(income?'保存收入':'保存支出'),
                  ),
                ),
                if(!income)...[
                Row(
                  children: [
                    Expanded(child: Text('一键记支出',style:Theme.of(ctx).textTheme.titleMedium)),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () async {
                        final nameC = TextEditingController();
                        final priceC = TextEditingController();
                        String tplCat = '餐饮';
                        final added = await showDialog<bool>(
                          context: ctx,
                          builder: (dCtx) => StatefulBuilder(
                            builder: (dCtx, setD) => AlertDialog(
                              title: const Text('添加自定义快捷模板'),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  TextField(
                                    controller: nameC,
                                    decoration: const InputDecoration(
                                      labelText: '模板名称（如：食堂午饭）',
                                    ),
                                  ),
                                  TextField(
                                    controller: priceC,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                          decimal: true,
                                        ),
                                    decoration: const InputDecoration(
                                      labelText: '默认金额（元）',
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 6,
                                    children:
                                        [
                                          '餐饮',
                                          '交通',
                                          '日用',
                                          '学习',
                                          '娱乐',
                                          '购物',
                                          '其他',
                                        ].map((c) {
                                          return ChoiceChip(
                                            label: Text(c),
                                            selected: tplCat == c,
                                            visualDensity:
                                                VisualDensity.compact,
                                            onSelected: (_) =>
                                                setD(() => tplCat = c),
                                          );
                                        }).toList(),
                                  ),
                                ],
                              ),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(dCtx, false),
                                  child: const Text('取消'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(dCtx, true),
                                  child: const Text('保存模板'),
                                ),
                              ],
                            ),
                          ),
                        );
                        final p = double.tryParse(priceC.text.trim());
                        if (added == true &&
                            nameC.text.trim().isNotEmpty &&
                            p != null &&
                            p > 0) {
                          await state.addQuickExpenseTemplate(
                            label: nameC.text,
                            category: tplCat,
                            amount: p,
                          );
                          setS(() {});
                        }
                      },
                      icon: const Icon(Icons.add, size: 16),
                      label: const Text('加模板'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 0,
                  children: [
                    for (int i = 0; i < state.quickExpenseTemplates.length; i++)
                      Builder(
                        builder: (_) {
                          final t = state.quickExpenseTemplates[i];
                          final label = (t['label'] ?? '').toString();
                          final cat = (t['category'] ?? '其他').toString();
                          final amt = (t['amount'] as num?)?.toDouble() ?? 0;
                          return InputChip(
                            avatar: const Icon(Icons.flash_on, size: 15),
                            label: Text(
                              '$label ¥${amt.toStringAsFixed(amt.truncateToDouble() == amt ? 0 : 1)}',
                            ),
                            onPressed: () async {
                              Navigator.pop(ctx);
                              await state.addTransaction(
                                amount: amt,
                                type: 'expense',
                                category: cat,
                                note: label,
                              );
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      '已记账：$label -¥${amt.toStringAsFixed(2)}',
                                    ),
                                  ),
                                );
                              }
                            },
                            onDeleted: () async {
                              await state.removeQuickExpenseTemplate(i);
                              setS(() {});
                            },
                          );
                        },
                      ),
                  ],
                ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }


  Future<void> _refresh(BuildContext context) async {
    try {
      await state.syncAll();
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('刷新失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = widgetService();
    // v2.2 P2：长辈简洁首页开关（本机 SharedPreferences）。关闭时完全走原标准首页。
    return _ElderModeHost(
      builder: (context, elderEnabled) => _TodayRefreshLayout(
        state: state,
        builder: (context, stripVisible) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // v2.0 管理员公告：顶部横幅（无公告时零高度，不影响首页一屏布局与既有测试）。
            AnnouncementBannerHost(service: service),
            // v2.1 手动刷新状态条：仅同步中或存在失败资源时显示，其余时刻零高度。
            if (stripVisible) _RefreshStatusStrip(state: state),
            Expanded(
              // 状态条占据安全区顶部时，由状态条承担顶部内边距，避免首页再次叠加状态栏高度。
              child: MediaQuery.removePadding(
                context: context,
                removeTop: stripVisible,
                child: elderEnabled
                    ? ElderHomeView(
                        state: state,
                        onRefresh: () => _refresh(context),
                        onOpenSettings: onOpenSettings,
                        onOpenFamily: onOpenFamily,
                        onQuickExpense: () => _showQuickExpenseSheet(context),
                        onQuickTodo: () => _showQuickAddTodo(context),
                        onUniversalScan: onUniversalScan,
                        onOpenAi: onOpenAi,
                      )
                    : HomeView(
                        startCompact: true,
                        state: state,
                        onPickRegion: () => _pickRegion(context),
                        onQuickExpense: () => _showQuickExpenseSheet(context),
                        onQuickTodo: () => _showQuickAddTodo(context),
                        onAddMetric: () => _showMetricDialog(context),
                        onRefresh: () => _refresh(context),
                        onOpenSettings: onOpenSettings,
                        onOpenFamily: onOpenFamily,
                        onOpenDrawer: onOpenDrawer,
                        onUniversalScan: onUniversalScan,
                        onOpenAi: onOpenAi,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  AnnouncementService widgetService() =>
      announcementService ?? AnnouncementService.instance;
}

/// 长辈简洁首页开关宿主：
/// - 首次挂载时懒加载本机开关（无 prefs / 异常时保持关闭，不抛错）；
/// - 仅当开关变化时重建，决定渲染 [ElderHomeView] 还是标准 [HomeView]。
/// 关闭时与改造前完全一致（标准首页路径不变）。
class _ElderModeHost extends StatefulWidget {
  const _ElderModeHost({required this.builder});

  final Widget Function(BuildContext context, bool elderEnabled) builder;

  @override
  State<_ElderModeHost> createState() => _ElderModeHostState();
}

class _ElderModeHostState extends State<_ElderModeHost> {
  @override
  void initState() {
    super.initState();
    unawaited(ElderModeStore.instance.load());
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ElderModeStore.instance,
      builder: (context, _) =>
          widget.builder(context, ElderModeStore.instance.enabled),
    );
  }
}

/// 只在「同步中 / 有失败资源」状态切换时重建首页外框：
/// 状态条出现时由它承担顶部安全区，HomeView 不再重复加状态栏高度；
/// 普通数据通知不触发这里重建（首页内部由 HomeView 自己的监听处理）。
class _TodayRefreshLayout extends StatefulWidget {
  const _TodayRefreshLayout({required this.state, required this.builder});

  final AppState state;
  final Widget Function(BuildContext context, bool stripVisible) builder;

  @override
  State<_TodayRefreshLayout> createState() => _TodayRefreshLayoutState();
}

class _TodayRefreshLayoutState extends State<_TodayRefreshLayout> {
  bool _stripVisible = false;

  bool get _computeVisible =>
      widget.state.isSyncing || widget.state.failedResources.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _stripVisible = _computeVisible;
    widget.state.addListener(_onState);
  }

  @override
  void didUpdateWidget(covariant _TodayRefreshLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_onState);
      widget.state.addListener(_onState);
      _stripVisible = _computeVisible;
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    final next = _computeVisible;
    if (next != _stripVisible && mounted) {
      setState(() => _stripVisible = next);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _stripVisible);
}

/// 首页紧凑刷新状态条（P0-B §4.2 / P0-C §5.2）：
/// - 同步中：「更新中…」→ ≥1.5 秒「更新中，已等待 X 秒…」→ ≥5 秒「网络较慢，当前显示上次数据，仍在更新」；
/// - 同步结束但有失败资源：「部分数据仍为上次版本：<失败资源名>」+「重试失败项」；
/// - 其余时刻零高度（不影响首页一屏布局与既有测试）。
class _RefreshStatusStrip extends StatefulWidget {
  const _RefreshStatusStrip({required this.state});

  final AppState state;

  @override
  State<_RefreshStatusStrip> createState() => _RefreshStatusStripState();
}

class _RefreshStatusStripState extends State<_RefreshStatusStrip> {
  Timer? _ticker;

  @override
  void dispose() {
    _ticker?.cancel();
    _ticker = null;
    super.dispose();
  }

  void _syncTicker() {
    if (widget.state.isSyncing) {
      _ticker ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
        if (!mounted) return;
        if (!widget.state.isSyncing) {
          _ticker?.cancel();
          _ticker = null;
        }
        setState(() {});
      });
    } else if (_ticker != null) {
      _ticker?.cancel();
      _ticker = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) {
        final s = widget.state;
        _syncTicker();
        final syncing = s.isSyncing;
        final failed = s.failedResources;
        if (!syncing && failed.isEmpty) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        final Widget content;
        if (syncing) {
          final started = s.syncStartedAt;
          final elapsed = started == null
              ? 0
              : DateTime.now().difference(started).inSeconds;
          final String text;
          if (s.dataMaybeStale) {
            text = '网络较慢，当前显示上次数据，仍在更新';
          } else if (s.isSyncSlow) {
            text = '更新中，已等待 $elapsed 秒…';
          } else {
            text = '更新中…';
          }
          content = Row(
            children: [
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  key: const ValueKey('home_refresh_status_text'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          );
        } else {
          final names = failed.map(s.resourceDisplayName).join('、');
          content = Row(
            children: [
              Icon(Icons.error_outline, size: 15, color: cs.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '部分数据仍为上次版本：$names',
                  key: const ValueKey('home_refresh_status_text'),
                  style: TextStyle(fontSize: 12, color: cs.error),
                ),
              ),
              TextButton(
                key: const ValueKey('home_refresh_retry_failed'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: () => unawaited(s.retryFailedResources()),
                child: const Text('重试失败项', style: TextStyle(fontSize: 12)),
              ),
            ],
          );
        }
        return SafeArea(
          top: true,
          bottom: false,
          child: Container(
            key: const ValueKey('home_refresh_status'),
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(10),
            ),
            child: content,
          ),
        );
      },
    );
  }
}
