// LifeOS v1.6 纪念日 / 倒数日页面（方案 §3.6、批次 0.7）。
//
// - 页面只依赖 [AnniversaryApi]（默认 [AnniversaryService.instance]，测试注入假实现，不连真实网络）；
// - 所有日期派生字段默认来自服务端 upcoming/reminders，但纯函数在 lib/utils/anniversary.dart 中与
//   服务端等价：Widget 测试 / 离线场景可直接用纯函数得到一致结果；
// - 不接系统推送 / 本地通知插件 / 桌面小组件：提醒只在本页与首页数据中展示，并调用 ack 记录已读；
// - 不用 AlertDialog：删除确认、操作菜单与分享卡片都走 showModalBottomSheet；
// - 全程 Wrap/ListView 自适应，320dp 窄屏可滚动、不溢出。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/anniversary_service.dart';
import '../utils/anniversary.dart';
import '../utils/lunar_calendar.dart';
import '../widgets/common/app_picker_fields.dart';

/// 所属分组：正数（已开始相伴的纪念日/生日）或倒数（倒计时目标 / 尚未到来的纪念日/生日）。
bool isPositiveGroup(ComputedAnniversary c) =>
    c.kind != AnniversaryKind.countdown && c.direction != AnniversaryDirection.future;

class AnniversaryPage extends StatefulWidget {
  const AnniversaryPage({super.key, this.service, this.today});

  /// 注入的接口实现；为空时使用 [AnniversaryService.instance]。
  final AnniversaryApi? service;

  /// 可注入的「今天」（Widget 测试固定日期）；为空时取本地日历日期。
  final DateTime? today;

  @override
  State<AnniversaryPage> createState() => _AnniversaryPageState();
}

class _AnniversaryPageState extends State<AnniversaryPage> {
  late final AnniversaryApi _api = widget.service ?? AnniversaryService.instance;

  bool _loading = true;
  String? _error;
  List<ComputedAnniversary> _items = const <ComputedAnniversary>[];
  List<AnniversaryReminder> _reminders = const <AnniversaryReminder>[];

  DateTime get _day => widget.today ?? todayLocal();

  Set<String> get _remindedIds => _reminders.map((r) => r.anniversaryId).toSet();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      // 列表页取全量记录并用与服务端等价的纯函数本地计算：已过期的固定倒数日也要显示「已过 N 天」，
      // 而 /upcoming 是窗口视图（会排除窗口外的固定倒数日），不适合做列表数据源。
      final results = await Future.wait<dynamic>([
        _api.list(),
        _api.reminders(today: _day),
      ]);
      final records = (results[0] as List<Anniversary>).toList();
      final items = records.map((r) => computeAnniversary(r, _day)).toList();
      final reminders = (results[1] as List<AnniversaryReminder>).toList();
      if (!mounted) return;
      setState(() {
        _items = sortUpcoming(items);
        _reminders = reminders;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _ack(AnniversaryReminder r) async {
    try {
      await _api.acknowledgeReminders(<String>[r.dedupKey], today: _day);
      await _load();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已标记为已提醒')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('标记失败：$e')));
    }
  }

  Future<void> _openForm({Anniversary? existing}) async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => AnniversaryFormPage(api: _api, today: _day, existing: existing),
      ),
    );
    if (saved == true) await _load();
  }

  Future<void> _openActions(ComputedAnniversary c) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(c.title, style: Theme.of(ctx).textTheme.titleMedium, maxLines: 2, overflow: TextOverflow.ellipsis),
                      if (c.isLunar)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            lunarNextOccurrenceSummary(c),
                            key: ValueKey('anniversary_detail_lunar_${c.id}'),
                            style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
                          ),
                        ),
                    ],
                  ),
                ),
                ListTile(
                  key: const ValueKey('anniversary_action_edit'),
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('编辑'),
                  onTap: () => Navigator.of(ctx).pop('edit'),
                ),
                ListTile(
                  key: const ValueKey('anniversary_action_share'),
                  leading: const Icon(Icons.ios_share_outlined),
                  title: const Text('分享卡片预览'),
                  onTap: () => Navigator.of(ctx).pop('share'),
                ),
                ListTile(
                  key: const ValueKey('anniversary_action_delete'),
                  leading: const Icon(Icons.delete_outline, color: kDanger),
                  title: const Text('删除', style: TextStyle(color: kDanger)),
                  onTap: () => Navigator.of(ctx).pop('delete'),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (action == 'edit') {
      final matches = _items.where((e) => e.id == c.id).map((e) => e.record).toList();
      await _openForm(existing: matches.isEmpty ? c.record : matches.first);
    } else if (action == 'share') {
      await _openShare(c);
    } else if (action == 'delete') {
      await _confirmDelete(c);
    }
  }

  Future<void> _confirmDelete(ComputedAnniversary c) async {
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('删除「${c.title}」？', style: Theme.of(ctx).textTheme.titleMedium),
                const SizedBox(height: 8),
                const Text('删除后不再出现在正数/倒数列表与提醒中；该操作不可撤销。'),
                const SizedBox(height: 16),
                FilledButton(
                  key: const ValueKey('anniversary_delete_confirm'),
                  style: FilledButton.styleFrom(backgroundColor: kDanger),
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: const Text('确认删除'),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  key: const ValueKey('anniversary_delete_cancel'),
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('取消'),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (ok != true || !mounted) return;
    try {
      await _api.delete(c.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已删除「${c.title}」')));
      await _load();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('删除失败：$e')));
    }
  }

  Future<void> _openShare(ComputedAnniversary c) async {
    String text;
    var fromServer = false;
    try {
      final res = await _api.shareCard(c.id, today: _day);
      if (res.text.trim().isNotEmpty) {
        text = res.text;
        fromServer = true;
      } else {
        text = buildLocalShareCardText(c, today: _day);
      }
    } catch (_) {
      // 网络不可用时仍展示本地按相同纯函数生成的卡片文本，并如实标注来源。
      text = buildLocalShareCardText(c, today: _day);
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _ShareCardSheet(text: text, fromServer: fromServer, kindLabel: c.kind.label),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(
        key: ValueKey('anniversary_loading'),
        child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator()),
      );
    }
    if (_error != null) {
      return ListView(
        key: const ValueKey('anniversary_error'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(24),
        children: [
          const SizedBox(height: 48),
          const Icon(Icons.cloud_off_outlined, size: 48),
          const SizedBox(height: 12),
          Text('加载失败：$_error', textAlign: TextAlign.center),
          const SizedBox(height: 16),
          Center(
            child: FilledButton.tonal(
              key: const ValueKey('anniversary_retry_button'),
              onPressed: _load,
              child: const Text('重试'),
            ),
          ),
        ],
      );
    }

    final remindedIds = _remindedIds;
    final positives = sortUpcoming(_items.where(isPositiveGroup));
    final countdowns = sortUpcoming(_items.where((c) => !isPositiveGroup(c)));
    final children = <Widget>[];

    if (_reminders.isNotEmpty) {
      children.add(_sectionTitle('今日提醒', count: _reminders.length, key: const ValueKey('anniversary_reminders_header')));
      children.add(const Padding(
        padding: EdgeInsets.only(bottom: 6),
        child: Text('仅在应用内展示（未接系统推送）；点「知道了」记录已读，同一 occurrence 不重复提示。', style: TextStyle(fontSize: 12)),
      ));
      for (final r in _reminders) {
        children.add(_ReminderTile(reminder: r, onAck: () => _ack(r)));
      }
      children.add(const SizedBox(height: 6));
    }

    if (_items.isEmpty) {
      children.add(Padding(
        key: const ValueKey('anniversary_empty_state'),
        padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 8),
        child: Column(
          children: [
            Icon(Icons.event_available_outlined, size: 56, color: Theme.of(context).colorScheme.outline),
            const SizedBox(height: 12),
            Text('还没有纪念日或倒数日', style: Theme.of(context).textTheme.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 6),
            const Text('记录相恋/结婚周年、家人生日或重要倒计时，支持每年/每月/每周重复与提前 1/3/7 天提醒。', textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const ValueKey('anniversary_empty_add_button'),
              onPressed: () => _openForm(),
              icon: const Icon(Icons.add),
              label: const Text('新增第一个'),
            ),
          ],
        ),
      ));
    } else {
      if (positives.isNotEmpty) {
        children.add(_sectionTitle('正数 · 已开始的纪念日与生日', count: positives.length, key: const ValueKey('anniversary_group_positive')));
        for (final c in positives) {
          children.add(_AnniversaryCard(c: c, remembered: remindedIds.contains(c.id), onTap: () => _openActions(c)));
        }
      }
      if (countdowns.isNotEmpty) {
        children.add(_sectionTitle('倒数 · 即将到来与倒计时目标', count: countdowns.length, key: const ValueKey('anniversary_group_countdown')));
        for (final c in countdowns) {
          children.add(_AnniversaryCard(c: c, remembered: remindedIds.contains(c.id), onTap: () => _openActions(c)));
        }
      }
    }
    children.add(const SizedBox(height: 24));

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        key: const ValueKey('anniversary_list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(kGapPage),
        children: children,
      ),
    );
  }

  Widget _sectionTitle(String text, {required int count, Key? key}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      key: key,
      padding: const EdgeInsets.only(top: 8, bottom: 6),
      child: Row(
        children: [
          Expanded(child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: cs.primary, fontWeight: FontWeight.w700))),
          Text('$count 项', style: Theme.of(context).textTheme.labelMedium?.copyWith(color: cs.outline)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('纪念日 · 正数与倒数'),
        actions: [
          IconButton(
            key: const ValueKey('anniversary_add_button'),
            tooltip: '新增纪念日',
            icon: const Icon(Icons.add),
            onPressed: () => _openForm(),
          ),
        ],
      ),
      body: SafeArea(child: _buildBody()),
    );
  }
}

// ---------------------------------------------------------------------------
// 颜色（不依赖 pages/theme，保持本页自包含；与 tokens.dart 中语义色一致）
// ---------------------------------------------------------------------------

const Color kDanger = Color(0xFFDC2626);
const double kGapPage = 12;
const double kGapCard = 10;
const double kRadiusCard = 16;

class _ReminderTile extends StatelessWidget {
  const _ReminderTile({required this.reminder, required this.onAck});
  final AnniversaryReminder reminder;
  final VoidCallback onAck;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      key: ValueKey('anniversary_reminder_${reminder.dedupKey}'),
      margin: const EdgeInsets.only(bottom: 6),
      color: cs.primaryContainer.withValues(alpha: 0.45),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
        child: Row(
          children: [
            Icon(reminder.reminderType == 'milestone' ? Icons.flag_outlined : Icons.notifications_active_outlined, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(reminder.message, style: Theme.of(context).textTheme.bodyMedium),
                  const SizedBox(height: 2),
                  Text('${reminder.label}${reminder.reminderType == 'milestone' ? ' · 里程碑' : ''}', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: cs.outline)),
                ],
              ),
            ),
            TextButton(
              key: ValueKey('anniversary_reminder_ack_${reminder.dedupKey}'),
              onPressed: onAck,
              child: const Text('知道了'),
            ),
          ],
        ),
      ),
    );
  }
}

class _AnniversaryCard extends StatelessWidget {
  const _AnniversaryCard({required this.c, required this.remembered, required this.onTap});
  final ComputedAnniversary c;
  final bool remembered;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final big = shareBigNumber(c);
    final ms = c.nextMilestone;
    final chips = <Widget>[
      _chip(context, c.isLunar ? Icons.nightlight_round_outlined : Icons.event_outlined,
          c.isLunar ? '${c.kind.label} · ${c.lunarAnchorLabel ?? formatDate(c.target)}' : '${c.kind.label} · ${formatDate(c.target)}'),
      if (c.isLunar) _Chip(text: '农历 · 下一次公历 ${c.nextOccurrence == null ? '—' : formatDate(c.nextOccurrence!)}', key: ValueKey('anniversary_lunar_chip_${c.id}')),
      if (c.repeatRule != RepeatRule.none) _chip(context, Icons.repeat, c.isLunar ? '每年（农历）' : c.repeatRule.label),
      if (c.direction == AnniversaryDirection.today) _Chip(text: c.kind == AnniversaryKind.countdown ? '今天到期' : '就是今天', highlight: true, key: ValueKey('anniversary_today_chip_${c.id}')),
      if (remembered) _Chip(text: '今日提醒', highlight: true, key: ValueKey('anniversary_reminder_chip_${c.id}')),
      if (c.isOverdueCountdown) _Chip(text: '已过期 ${c.daysPassed} 天', key: ValueKey('anniversary_overdue_chip_${c.id}')),
      if (ms != null)
        _Chip(
          key: ValueKey('anniversary_milestone_chip_${c.id}'),
          text: ms.daysRemaining == 0 ? '今天 · 里程碑 ${ms.label}' : '里程碑 ${ms.label}（${formatDate(ms.date)} · 还有 ${ms.daysRemaining} 天）',
        ),
    ];
    return Card(
      key: ValueKey('anniversary_card_${c.id}'),
      margin: const EdgeInsets.only(bottom: kGapCard),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(kRadiusCard), side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.6))),
      child: InkWell(
        borderRadius: BorderRadius.circular(kRadiusCard),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      c.title,
                      style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right, size: 20, color: cs.outline),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Text(
                    '${big.number}',
                    key: ValueKey('anniversary_big_number_${c.id}'),
                    style: theme.textTheme.headlineLarge?.copyWith(fontWeight: FontWeight.w800, color: cs.primary, height: 1.05),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '${big.unit} · ${big.headline}',
                      style: theme.textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                nextOccurrenceSummary(c),
                key: ValueKey('anniversary_next_${c.id}'),
                style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              if (c.isLunar) ...[
                const SizedBox(height: 2),
                Text(
                  lunarNextOccurrenceSummary(c),
                  key: ValueKey('anniversary_lunar_next_${c.id}'),
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(spacing: 6, runSpacing: 6, children: chips),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(BuildContext context, IconData icon, String text) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: cs.surfaceContainerHighest.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(8)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: cs.onSurfaceVariant),
          const SizedBox(width: 3),
          Text(text, style: Theme.of(context).textTheme.labelSmall),
        ],
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({super.key, required this.text, this.highlight = false});
  final String text;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: highlight ? cs.primary : cs.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(text, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: highlight ? cs.onPrimary : cs.onSurface)),
    );
  }
}

class _ShareCardSheet extends StatelessWidget {
  const _ShareCardSheet({required this.text, required this.fromServer, required this.kindLabel});
  final String text;
  final bool fromServer;
  final String kindLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return SafeArea(
      key: const ValueKey('anniversary_share_sheet'),
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(context).viewInsets.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text('分享卡片预览', style: theme.textTheme.titleMedium)),
                Text(fromServer ? '服务端卡片' : '本地生成', style: theme.textTheme.labelSmall?.copyWith(color: cs.outline)),
              ],
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(kRadiusCard),
                border: Border.all(color: cs.primary.withValues(alpha: 0.5)),
                color: cs.primaryContainer.withValues(alpha: 0.35),
              ),
              child: SelectableText(
                text,
                key: const ValueKey('anniversary_share_text'),
                style: theme.textTheme.bodyLarge?.copyWith(height: 1.6),
              ),
            ),
            const SizedBox(height: 12),
            const Text('纯文本摘要，可直接复制发送；不生成图片文件，也不接入第三方分享 SDK。', style: TextStyle(fontSize: 12)),
            const SizedBox(height: 12),
            FilledButton.icon(
              key: const ValueKey('anniversary_share_copy'),
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: text));
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制卡片文本')));
              },
              icon: const Icon(Icons.copy_outlined),
              label: const Text('复制卡片文本'),
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const ValueKey('anniversary_share_close'),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新增 / 编辑表单
// ---------------------------------------------------------------------------

class AnniversaryFormPage extends StatefulWidget {
  const AnniversaryFormPage({super.key, required this.api, this.today, this.existing});
  final AnniversaryApi api;
  final DateTime? today;
  final Anniversary? existing;

  @override
  State<AnniversaryFormPage> createState() => _AnniversaryFormPageState();
}

class _AnniversaryFormPageState extends State<AnniversaryFormPage> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _titleCtrl;
  late final TextEditingController _milestonesCtrl;
  late final TextEditingController _noteCtrl;

  late AnniversaryKind _kind;
  late RepeatRule _repeat;
  DateTime? _target;
  late Set<int> _remindDays;
  String? _submitError;
  bool _saving = false;

  /// 日历类型：'solar'（公历，默认）或 'lunar'（农历）。
  String _calendarType = 'solar';

  /// 农历月（1=正月…12=腊月）、日（1=初一…30=三十）、是否闰月。
  int? _lunarMonth;
  int? _lunarDay;
  bool _lunarLeap = false;

  bool get _editing => widget.existing != null;
  DateTime get _todayRef => widget.today ?? todayLocal();

  /// 计算可选闰月/回显所用的农历年：编辑已有农历记录取原锚点农历年，否则取今天/已选日期。
  int get _lunarBaseYear {
    final e = widget.existing;
    if (e != null && _calendarType == 'lunar') {
      final l = solarToLunar(parseDateOnly(e.targetDate) ?? _todayRef);
      if (l != null) return l.lunarYear;
    }
    final l = solarToLunar(_target ?? _todayRef) ?? solarToLunar(_todayRef);
    return l?.lunarYear ?? 2026;
  }

  LunarOccurrence? get _lunarOccurrence {
    final m = _lunarMonth;
    final d = _lunarDay;
    if (m == null || d == null) return null;
    return nextLunarOccurrenceInfo(month: m, day: d, isLeapOriginal: _lunarLeap, from: _todayRef);
  }

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleCtrl = TextEditingController(text: e?.title ?? '');
    _milestonesCtrl = TextEditingController(text: (e?.milestones ?? kDefaultMilestones).join(','));
    _noteCtrl = TextEditingController(text: e?.note ?? '');
    _kind = e?.kind ?? AnniversaryKind.anniversary;
    _repeat = e?.repeatRule ?? RepeatRule.yearly;
    _target = e == null ? null : parseDateOnly(e.targetDate);
    _remindDays = <int>{...(e?.remindDays ?? kDefaultRemindDays)};
    _calendarType = (e?.calendarType == 'lunar') ? 'lunar' : 'solar';
    if (_calendarType == 'lunar' && e != null) {
      // 编辑已有农历记录：回显原锚点日期的农历月/日/闰月标识。
      final l = solarToLunar(parseDateOnly(e.targetDate) ?? _todayRef);
      _lunarMonth = l?.lunarMonth;
      _lunarDay = l?.lunarDay;
      _lunarLeap = l?.isLeap ?? false;
    }
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _milestonesCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = _target ?? widget.today ?? todayLocal();
    final picked = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: DateTime(kTargetYearMin, 1, 1),
      lastDate: DateTime(kTargetYearMax, 12, 31),
      helpText: '选择目标日期',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked != null && mounted) {
      setState(() => _target = dateOnly(picked.year, picked.month, picked.day));
    }
  }

  void _onKindChanged(AnniversaryKind k) {
    setState(() {
      _kind = k;
      // 切换类型时给一个合理的重复默认值（仍可手动改）。
      if (!_editing) _repeat = k == AnniversaryKind.countdown ? RepeatRule.none : RepeatRule.yearly;
    });
  }

  void _onCalendarTypeChanged(String type) {
    if (type == _calendarType) return;
    setState(() {
      _calendarType = type;
      if (type == 'lunar') {
        // 切到农历时用当前日期（或已选公历日期）的农历月日作默认值，避免空选。
        if (_lunarMonth == null || _lunarDay == null) {
          final l = solarToLunar(_target ?? _todayRef) ?? solarToLunar(_todayRef);
          _lunarMonth = l?.lunarMonth ?? 1;
          _lunarDay = l?.lunarDay ?? 1;
          _lunarLeap = l?.isLeap ?? false;
        }
        // 农历只支持每年重复或不重复。
        if (_repeat != RepeatRule.yearly && _repeat != RepeatRule.none) _repeat = RepeatRule.yearly;
      }
    });
  }

  List<AppDropdownOption<int>> _lunarMonthOptions() {
    final leap = lunarLeapMonth(_lunarBaseYear);
    final opts = <AppDropdownOption<int>>[];
    for (var m = 1; m <= 12; m++) {
      opts.add(AppDropdownOption<int>(value: m * 2, label: lunarMonthName(m)));
      if (leap == m) {
        opts.add(AppDropdownOption<int>(
          value: m * 2 + 1,
          label: '闰${lunarMonthName(m)}',
          subtitle: '$_lunarBaseYear 年有闰${lunarMonthName(m)}',
        ));
      }
    }
    return opts;
  }

  int _lunarMonthValue() {
    final m = _lunarMonth;
    if (m == null) return 0;
    return m * 2 + (_lunarLeap ? 1 : 0);
  }

  List<AppDropdownOption<int>> _lunarDayOptions() {
    final month = _lunarMonth ?? 1;
    var maxDay = 30;
    if (_lunarLeap) {
      final d = lunarMonthDays(_lunarBaseYear, month, isLeap: true);
      if (d > 0) maxDay = d;
    }
    return <AppDropdownOption<int>>[
      for (var d = 1; d <= maxDay; d++) AppDropdownOption<int>(value: d, label: lunarDayName(d)),
    ];
  }

  void _onLunarMonthChanged(int? v) {
    if (v == null || v <= 1) return;
    final month = v ~/ 2;
    final leap = v.isOdd;
    setState(() {
      _lunarMonth = month;
      _lunarLeap = leap;
      var maxDay = 30;
      if (leap) {
        final d = lunarMonthDays(_lunarBaseYear, month, isLeap: true);
        if (d > 0) maxDay = d;
      }
      if (_lunarDay == null || _lunarDay! > maxDay) _lunarDay = maxDay;
    });
  }

  void _applyFestival(LunarFestivalPreset p) {
    final year = _lunarBaseYear;
    // 除夕 = 当年腊月最后一天（廿九或三十）。
    final day = p.day == 0 ? lunarMonthDays(year, 12) : p.day;
    setState(() {
      _lunarMonth = p.month;
      _lunarLeap = false;
      _lunarDay = day <= 0 ? 1 : day;
      if (_titleCtrl.text.trim().isEmpty) _titleCtrl.text = p.name;
    });
  }

  Widget _buildLunarPreview(ThemeData theme, ColorScheme cs) {
    final occ = _lunarOccurrence;
    if (occ == null) {
      return Text(
        '请选择农历月份与日期',
        key: const ValueKey('anniversary_form_lunar_preview'),
        style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
      );
    }
    final days = diffDays(_todayRef, occ.date);
    final buf = StringBuffer();
    if (_lunarLeap && !occ.isLeap) {
      buf.write('${occ.lunarYear} 年无闰${lunarMonthName(occ.month)}，按平月同日计；');
    }
    if (occ.adjusted) {
      buf.write('${occ.lunarYear} 年${lunarMonthName(occ.month, isLeap: occ.isLeap)}无三十，按当月最后一天计；');
    }
    final when = days == 0 ? '就是今天' : (days > 0 ? '$days 天后' : '已过 ${-days} 天');
    buf.write('${occ.label} · 下一次公历 ${formatDate(occ.date)}（$when）');
    return Container(
      key: const ValueKey('anniversary_form_lunar_preview'),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(color: cs.surfaceContainerHighest.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(8)),
      child: Text(buf.toString(), style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
    );
  }

  List<int>? _parseMilestones() {
    final raw = _milestonesCtrl.text.trim();
    if (raw.isEmpty) return const <int>[];
    final parts = raw.split(RegExp(r'[,，、\s]+')).where((s) => s.isNotEmpty).toList();
    final out = <int>{};
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 1 || v > kMilestoneMaxDays) return null;
      out.add(v);
    }
    final list = out.toList()..sort();
    if (list.length > kMilestonesMaxCount) return null;
    return list;
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _submitError = null);
    if (!(_formKey.currentState?.validate() ?? false)) return;
    String targetDateStr;
    if (_calendarType == 'lunar') {
      if (_lunarMonth == null || _lunarDay == null) {
        setState(() => _submitError = '请选择农历月份与日期');
        return;
      }
      final existingAnchor = _editing && widget.existing!.calendarType == 'lunar'
          ? solarToLunar(parseDateOnly(widget.existing!.targetDate) ?? _todayRef)
          : null;
      final unchanged = existingAnchor != null &&
          existingAnchor.lunarMonth == _lunarMonth &&
          existingAnchor.lunarDay == _lunarDay &&
          existingAnchor.isLeap == _lunarLeap;
      if (unchanged) {
        // 未改农历月日：保留原锚点公历日期，避免「腊月三十」被重锚成下一个平年的廿九。
        targetDateStr = widget.existing!.targetDate;
        _target = parseDateOnly(targetDateStr);
      } else {
        final occ = _lunarOccurrence;
        if (occ == null) {
          setState(() => _submitError = '该农历日期暂不支持（超出 1900–2100 年）');
          return;
        }
        targetDateStr = formatDate(occ.date);
        _target = occ.date;
      }
    } else {
      if (_target == null) {
        setState(() => _submitError = '请选择日期');
        return;
      }
      targetDateStr = formatDate(_target!);
    }
    final milestones = _parseMilestones();
    if (milestones == null) {
      setState(() => _submitError = '里程碑需为 1–$kMilestoneMaxDays 的整数天，用逗号分隔，最多 $kMilestonesMaxCount 个');
      return;
    }
    final remind = _remindDays.toList()..sort();
    final draftError = validateAnniversaryDraft(
      title: _titleCtrl.text,
      targetDate: targetDateStr,
      remindDays: remind,
      milestones: milestones,
      note: _noteCtrl.text,
      calendarType: _calendarType,
      lunarMonth: _calendarType == 'lunar' ? _lunarMonth : null,
      lunarDay: _calendarType == 'lunar' ? _lunarDay : null,
      lunarLeap: _calendarType == 'lunar' && _lunarLeap,
    );
    if (draftError != null) {
      setState(() => _submitError = draftError);
      return;
    }
    final draft = Anniversary(
      id: widget.existing?.id ?? '',
      title: _titleCtrl.text.trim(),
      kind: _kind,
      targetDate: targetDateStr,
      repeatRule: _repeat,
      calendarType: _calendarType,
      remindDays: remind,
      milestones: milestones,
      note: _noteCtrl.text.trim(),
    );
    setState(() => _saving = true);
    try {
      if (_editing) {
        await widget.api.update(widget.existing!.id, draft);
      } else {
        await widget.api.create(draft);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _submitError = '保存失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(_editing ? '编辑纪念日' : '新增纪念日')),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            key: const ValueKey('anniversary_form'),
            padding: const EdgeInsets.all(kGapPage),
            children: [
              TextFormField(
                key: const ValueKey('anniversary_form_title'),
                controller: _titleCtrl,
                maxLength: kTitleMax,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: '标题', hintText: '例如：结婚纪念日 / 项目上线倒计时', border: OutlineInputBorder()),
                validator: (v) {
                  final t = (v ?? '').trim();
                  if (t.isEmpty) return '请填写标题';
                  if (t.length > kTitleMax) return '标题不能超过 $kTitleMax 个字';
                  return null;
                },
              ),
              const SizedBox(height: 8),
              Text('类型', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final k in AnniversaryKind.values)
                    ChoiceChip(
                      key: ValueKey('anniversary_form_kind_${k.wire}'),
                      label: Text(k.label),
                      selected: _kind == k,
                      onSelected: (_) => _onKindChanged(k),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Text('日历类型', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  ChoiceChip(
                    key: const ValueKey('anniversary_form_calendar_solar'),
                    label: const Text('公历'),
                    selected: _calendarType == 'solar',
                    onSelected: (_) => _onCalendarTypeChanged('solar'),
                  ),
                  ChoiceChip(
                    key: const ValueKey('anniversary_form_calendar_lunar'),
                    label: const Text('农历'),
                    selected: _calendarType == 'lunar',
                    onSelected: (_) => _onCalendarTypeChanged('lunar'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_calendarType == 'solar') ...[
                Text('目标日期（公历）', style: theme.textTheme.labelLarge),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const ValueKey('anniversary_form_date'),
                  onPressed: _pickDate,
                  icon: const Icon(Icons.calendar_today_outlined, size: 18),
                  label: Text(_target == null ? '选择日期' : formatDate(_target!)),
                ),
              ] else ...[
                Text('农历日期（月 / 日）', style: theme.textTheme.labelLarge),
                const SizedBox(height: 6),
                AppDropdownField<int>(
                  key: const ValueKey('anniversary_form_lunar_month'),
                  label: '农历月份',
                  value: _lunarMonth == null ? null : _lunarMonthValue(),
                  items: _lunarMonthOptions(),
                  onChanged: _onLunarMonthChanged,
                  prefixIcon: Icons.nightlight_round_outlined,
                ),
                const SizedBox(height: 8),
                AppDropdownField<int>(
                  key: const ValueKey('anniversary_form_lunar_day'),
                  label: '农历日期',
                  value: _lunarDay,
                  items: _lunarDayOptions(),
                  onChanged: (v) => setState(() => _lunarDay = v),
                  prefixIcon: Icons.calendar_today_outlined,
                ),
                const SizedBox(height: 6),
                _buildLunarPreview(theme, cs),
                const SizedBox(height: 10),
                Text('节日快捷选择', style: theme.textTheme.labelLarge),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final p in kLunarFestivalPresets)
                      ActionChip(
                        key: ValueKey('anniversary_form_festival_${p.name}'),
                        label: Text(p.name),
                        onPressed: () => _applyFestival(p),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 12),
              Text('重复规则', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final r in RepeatRule.values)
                    if (_calendarType == 'solar' || r == RepeatRule.yearly || r == RepeatRule.none)
                      ChoiceChip(
                      key: ValueKey('anniversary_form_repeat_${r.wire}'),
                      label: Text(r.label),
                      selected: _repeat == r,
                      onSelected: (_) => setState(() => _repeat = r),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Text('提前提醒（当天始终提醒）', style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final d in kAnniversaryRemindDays)
                    FilterChip(
                      key: ValueKey('anniversary_form_remind_$d'),
                      label: Text('提前 $d 天'),
                      selected: _remindDays.contains(d),
                      onSelected: (on) => setState(() {
                        if (on) {
                          _remindDays.add(d);
                        } else {
                          _remindDays.remove(d);
                        }
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const ValueKey('anniversary_form_milestones'),
                controller: _milestonesCtrl,
                keyboardType: TextInputType.text,
                decoration: const InputDecoration(
                  labelText: '里程碑（整数天，逗号分隔）',
                  hintText: '100,365,1000',
                  helperText: '默认 100,365,1000；留空表示不设天数里程碑（整年周年仍自动计算）',
                  helperMaxLines: 2,
                  border: OutlineInputBorder(),
                ),
                validator: (v) => _parseMilestones() == null ? '里程碑需为 1–$kMilestoneMaxDays 的整数，最多 $kMilestonesMaxCount 个' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const ValueKey('anniversary_form_note'),
                controller: _noteCtrl,
                maxLength: kNoteMax,
                maxLines: 3,
                minLines: 2,
                decoration: const InputDecoration(labelText: '备注（可选）', border: OutlineInputBorder()),
              ),
              if (_submitError != null) ...[
                const SizedBox(height: 4),
                Container(
                  key: const ValueKey('anniversary_form_error'),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: cs.errorContainer.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(8)),
                  child: Text(_submitError!, style: TextStyle(color: cs.error)),
                ),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const ValueKey('anniversary_form_save'),
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.check),
                label: Text(_saving ? '保存中…' : '保存'),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                key: const ValueKey('anniversary_form_cancel'),
                onPressed: _saving ? null : () => Navigator.of(context).pop(false),
                child: const Text('取消'),
              ),
              const SizedBox(height: 24),
            ],
          ),
        ),
      ),
    );
  }
}
