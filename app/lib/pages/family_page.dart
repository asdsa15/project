import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/family_entry_prefs.dart';
import '../theme/tokens.dart';
import '../utils/footprint.dart';
import '../utils/time_format.dart';
import '../utils/trip_scope.dart';
import '../widgets/member_avatar.dart';
import 'assets_depreciation_page.dart';
import 'family_chat_page.dart';
import 'family_hub_page.dart';
import 'family_plan_hub_page.dart';
import 'travel_page.dart';

/// 家庭页「足迹」入口的统计行：与足迹页「全家」视图同一口径。
///
/// 只统计家庭可见且已发生的行程：
/// - `visibility == 'self'` 的私人行程（无论属于谁）不计入家庭口径；
/// - 未来计划（`start_date` 晚于今天）不计入「已点亮」；
/// - `owner_id` 为空的历史家庭行仍属于家庭共享历史，按家庭可见计入。
String familyTripStatLine(
  List<Map<String, dynamic>> trips, {
  String? currentMemberId,
  DateTime? today,
}) {
  final scope = deriveTripScope(
    TripScopeFilter(
      trips: trips,
      currentMemberId: currentMemberId,
      view: kTripScopeAll,
      today: today,
    ),
  );
  final summary = summarizeTrips(
    scope.occurredTrips,
    kTravelKnownProvinceShortNames,
  );
  return '已点亮 ${summary.litProvinceCount} 省 · ${summary.cityCount} 城';
}

/// Tab 3：家庭首页（v1.7）。首行固定「家庭聊天」入口卡 → 独立全屏 FamilyChatPage；
/// 其余入口：家庭协作（购物/家务/纪念日/用药）、足迹、家庭周期订阅、证件保单。
/// 原聊天区/输入栏/提及/图片预览已迁出到 family_chat_page.dart。
class FamilyPage extends StatefulWidget {
  final AppState state;
  final VoidCallback? onOpenDrawer;
  const FamilyPage({super.key, required this.state, this.onOpenDrawer});

  @override
  State<FamilyPage> createState() => _FamilyPageState();
}

class _FamilyPageState extends State<FamilyPage> {
  /// v2.3 家庭入口分区：默认展开「证件保单」（主入口）；订阅收在「更多」里，点开即切换面板。
  String _panel = FamilyEntryCatalog.certs;
  String _chatDraft = '';

  /// v2.3 按成员（currentMember.id）保存本机入口排序 / 显隐 / 恢复默认。
  FamilyEntryPrefs _entries = FamilyEntryPrefs.defaults();
  String _entriesMemberId = '';

  String get _memberId =>
      (widget.state.currentMember?['id'] ?? '').toString().trim();

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
    unawaited(_reloadChatDraft());
    unawaited(_loadEntries());
  }

  Future<void> _loadEntries() async {
    final id = _memberId;
    final loaded = await FamilyEntryPrefs.load(id);
    if (!mounted) return;
    setState(() {
      _entries = loaded;
      _entriesMemberId = id;
    });
  }

  Future<void> _saveEntries() async {
    await _entries.save(_memberId);
  }

  /// v2.3：家庭入口编辑（按人排序 / 显隐 / 恢复默认）；隐藏入口不撤销任何权限。
  Future<void> _showEntriesSheet() async {
    const scope = FamilyEntryScope.familyPage;
    final labels = FamilyEntryCatalog.familyPageLabels;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          void changed() {
            setState(() {});
            setSheet(() {});
            unawaited(_saveEntries());
          }

          final cs = Theme.of(ctx).colorScheme;
          final member = _memberId.isEmpty ? '本机' : _memberId;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                key: const ValueKey('family-entries-sheet'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('编辑家庭入口', style: Theme.of(ctx).textTheme.titleMedium),
                      ),
                      TextButton(
                        key: const ValueKey('family-entries-reset'),
                        onPressed: () {
                          setState(() {
                            _entries.reset(scope);
                            _panel = FamilyEntryCatalog.certs;
                          });
                          changed();
                        },
                        child: const Text('恢复默认'),
                      ),
                    ],
                  ),
                  Text(
                    '按人保存在本机（当前：$member）；「家庭聊天」固定首位；隐藏入口不撤销权限，可随时在此恢复。',
                    style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 6),
                  ...List<Widget>.generate(_entries.familyOrder.length, (i) {
                    final id = _entries.familyOrder[i];
                    return Row(
                      key: ValueKey('family-entry-row-$id'),
                      children: [
                        Expanded(
                          child: Text(
                            labels[id] ?? id,
                            style: const TextStyle(fontSize: 14),
                          ),
                        ),
                        IconButton(
                          key: ValueKey('family-entry-up-$id'),
                          tooltip: '上移',
                          onPressed: i == 0
                              ? null
                              : () {
                                  _entries.move(scope, id, -1);
                                  changed();
                                },
                          icon: const Icon(Icons.arrow_upward, size: 20),
                        ),
                        IconButton(
                          key: ValueKey('family-entry-down-$id'),
                          tooltip: '下移',
                          onPressed: i == _entries.familyOrder.length - 1
                              ? null
                              : () {
                                  _entries.move(scope, id, 1);
                                  changed();
                                },
                          icon: const Icon(Icons.arrow_downward, size: 20),
                        ),
                        Switch(
                          key: ValueKey('family-entry-toggle-$id'),
                          value: !_entries.isHidden(scope, id),
                          onChanged: (v) {
                            setState(() {
                              _entries.setHidden(scope, id, !v);
                              if (!v && id == _panel) _panel = '';
                            });
                            changed();
                          },
                        ),
                      ],
                    );
                  }),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      key: const ValueKey('family-entries-done'),
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('完成'),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  void didUpdateWidget(covariant FamilyPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.state, widget.state)) {
      oldWidget.state.removeListener(_onStateChanged);
      widget.state.addListener(_onStateChanged);
      _chatDraft = '';
      unawaited(_reloadChatDraft());
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    if (_memberId != _entriesMemberId) unawaited(_loadEntries());
    setState(() {});
  }

  /// v1.7：家庭聊天本机草稿（用于入口卡副标题提示「草稿：…」）。
  Future<void> _reloadChatDraft() async {
    try {
      final draft = await widget.state.loadChatDraft();
      if (!mounted) return;
      setState(() => _chatDraft = draft);
    } catch (_) {
      // 草稿读取失败不影响家庭首页其他内容。
    }
  }

  Future<void> _openChat() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => FamilyChatPage(state: widget.state)),
    );
    if (!mounted) return;
    await _reloadChatDraft();
    unawaited(widget.state.refreshMessages());
  }

  /// 成员抽屉 @TA：带上已有草稿 + `@name ` 直接进入聊天页（光标落在提及后）。
  Future<void> _openChatWithMention(Map<String, dynamic> member) async {
    final memberId = member['id']?.toString();
    final memberName = (member['name'] ?? '').toString();
    String draft = '';
    try {
      draft = await widget.state.loadChatDraft();
    } catch (_) {
      draft = '';
    }
    if (!mounted) return;
    String seed = '';
    if (memberName.isNotEmpty && !draft.contains('@$memberName')) {
      final base = draft.isEmpty || draft.endsWith(' ') || draft.endsWith('\n')
          ? draft
          : '$draft ';
      seed = '$base@$memberName ';
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => FamilyChatPage(
          state: widget.state,
          initialText: seed.isNotEmpty ? seed : null,
          initialMemberId: seed.isNotEmpty ? null : memberId,
        ),
      ),
    );
    if (!mounted) return;
    await _reloadChatDraft();
    unawaited(widget.state.refreshMessages());
  }

  /// 家庭聊天入口卡副标题：草稿/待发提醒优先，其次最近一条已确认消息摘要。
  String _chatEntrySubtitle(AppState s) {
    final draft = _chatDraft.trim();
    final confirmed = s.latestFamilyMessage;
    String? digest;
    if (confirmed != null) {
      final content = (confirmed['content'] ?? '').toString().trim();
      final image = (confirmed['image_url'] ?? '').toString();
      final author = (confirmed['author_name'] ?? '').toString();
      final name = author.isNotEmpty ? author : '家人';
      String body;
      if (image.isNotEmpty) {
        body = (content.isEmpty || content == '[图片]') ? '照片' : '照片 · $content';
      } else {
        body = content;
      }
      body = body.replaceAll('\n', ' ');
      if (body.length > 24) body = '${body.substring(0, 24)}…';
      final time = formatMessageTime(confirmed['created_at']);
      digest = '$name：$body${time.isEmpty ? '' : ' · $time'}';
    }
    final pending = s.messages.where((m) => m['_local_pending'] == true).length;
    final parts = <String>[];
    if (draft.isNotEmpty) {
      final short = draft.replaceAll('\n', ' ');
      parts.add('草稿：${short.length > 18 ? '${short.substring(0, 18)}…' : short}');
    }
    if (pending > 0) parts.add('$pending 条待发送');
    if (parts.isEmpty) return digest ?? '还没有消息，发一条让家人看到';
    return parts.join(' · ');
  }

  Future<void> _addSubDialog() async {
    final nameCtrl = TextEditingController();
    final amountCtrl = TextEditingController();
    final dateCtrl = TextEditingController(
      text: DateTime.now()
          .add(const Duration(days: 30))
          .toIso8601String()
          .substring(0, 10),
    );
    String cycle = 'monthly';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('新增家庭周期订阅'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '服务名称'),
              ),
              TextField(
                controller: amountCtrl,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: const InputDecoration(labelText: '金额（元）'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                children:
                    const [
                          ('monthly', '按月'),
                          ('quarterly', '按季'),
                          ('yearly', '按年'),
                        ]
                        .map(
                          (pair) => ChoiceChip(
                            label: Text(pair.$2),
                            selected: cycle == pair.$1,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setD(() => cycle = pair.$1),
                          ),
                        )
                        .toList(),
              ),
              TextField(
                controller: dateCtrl,
                decoration: const InputDecoration(
                  labelText: '下次扣费日 (YYYY-MM-DD)',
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
      ),
    );
    final amt = double.tryParse(amountCtrl.text);
    if (ok == true && nameCtrl.text.trim().isNotEmpty && amt != null) {
      await widget.state.addSubscription(
        name: nameCtrl.text,
        amount: amt,
        billingCycle: cycle,
        nextBillingDate: dateCtrl.text.trim(),
      );
    }
  }

  Future<void> _addCertDialog() async {
    final nameCtrl = TextEditingController();
    String certType = '车险/保单';
    final dateCtrl = TextEditingController(
      text: DateTime.now()
          .add(const Duration(days: 90))
          .toIso8601String()
          .substring(0, 10),
    );
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: const Text('新增家庭证件/保单提醒'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameCtrl,
                decoration: const InputDecoration(labelText: '名称（如 车险/护照/驾照）'),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: const ['车险/保单', '证件/护照', '年检/合同', '其他']
                    .map(
                      (c) => ChoiceChip(
                        label: Text(c),
                        selected: certType == c,
                        visualDensity: VisualDensity.compact,
                        onSelected: (_) => setD(() => certType = c),
                      ),
                    )
                    .toList(),
              ),
              TextField(
                controller: dateCtrl,
                decoration: const InputDecoration(
                  labelText: '到期日 (YYYY-MM-DD)',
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
      ),
    );
    if (ok == true && nameCtrl.text.trim().isNotEmpty) {
      await widget.state.addCertificate(
        name: nameCtrl.text,
        certType: certType,
        expiryDate: dateCtrl.text,
      );
    }
  }

  Future<void> _showFamilyAddSheet(BuildContext context) async {
    final cs = Theme.of(context).colorScheme;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            key: const ValueKey('family-add-sheet'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('添加家庭共享事项', style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 10,
                childAspectRatio: 2.5,
                children: [
                  _sheetTile(
                    ctx,
                    cs,
                    Icons.subscriptions_outlined,
                    '新增周期订阅',
                    () => _addSubDialog(),
                  ),
                  _sheetTile(
                    ctx,
                    cs,
                    Icons.badge_outlined,
                    '新增证件/保单',
                    () => _addCertDialog(),
                  ),
                  _sheetTile(
                    ctx,
                    cs,
                    Icons.devices_other_outlined,
                    '大件资产折旧',
                    () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) =>
                              AssetsDepreciationPage(state: widget.state),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sheetTile(
    BuildContext ctx,
    ColorScheme cs,
    IconData icon,
    String label,
    VoidCallback onTap,
  ) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () {
        Navigator.pop(ctx);
        onTap();
      },
      child: Ink(
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: BorderRadius.circular(14),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: [
            Icon(icon, color: cs.primary, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                label,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatLastSeen(String? iso) {
    if (iso == null || iso.isEmpty) return '暂无在线记录';
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return '暂无在线记录';
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return '刚刚活跃';
    if (diff.inMinutes < 60) return '${diff.inMinutes} 分钟前活跃';
    if (diff.inHours < 24) return '${diff.inHours} 小时前活跃';
    return '${dt.month}-${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
  }

  Widget _buildMembersEndDrawer(BuildContext context, AppState s) {
    final cs = Theme.of(context).colorScheme;
    final members = s.familyMembers;
    final onlineCount = members.where((m) => m['is_online'] == true).length;

    return Drawer(
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              color: cs.primaryContainer.withValues(alpha: 0.55),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.groups, color: cs.primary),
                      const SizedBox(width: 8),
                      Text(
                        '家庭成员状态',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '当前在线 $onlineCount / ${members.length} 人（5 分钟内活跃视为在线）',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            Expanded(
              child: members.isEmpty
                  ? const Center(child: Text('暂无成员信息，请下拉刷新同步'))
                  : ListView.separated(
                      itemCount: members.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, i) {
                        final m = members[i];
                        final name = (m['name'] ?? '家人').toString();
                        final online = m['is_online'] == true;
                        final isMe =
                            m['id']?.toString() ==
                            s.currentMember?['id']?.toString();
                        return ListTile(
                          leading: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              MemberAvatar(
                                name: name,
                                avatarUrl: (m['avatar_url'] ?? '').toString().trim(),
                                state: s,
                                radius: 20,
                              ),
                              Positioned(
                                right: -2,
                                bottom: -2,
                                child: Container(
                                  width: 12,
                                  height: 12,
                                  decoration: BoxDecoration(
                                    color: online
                                        ? const Color(0xFF10B981)
                                        : Colors.grey.shade400,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white,
                                      width: 2,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          title: Text('$name${isMe ? '（我）' : ''}'),
                          subtitle: Text(
                            '${online ? '在线' : '离线'} · ${_formatLastSeen(m['last_seen_at']?.toString())}',
                            style: TextStyle(
                              fontSize: 12,
                              color: online
                                  ? const Color(0xFF059669)
                                  : Colors.grey,
                            ),
                          ),
                          trailing: isMe
                              ? null
                              : TextButton(
                                  onPressed: () {
                                    Navigator.pop(context);
                                    unawaited(_openChatWithMention(m));
                                  },
                                  child: const Text('@TA'),
                                ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: s.isSyncing ? null : () => s.syncAll(),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('刷新在线状态'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final onlineCount = s.familyMembers
        .where((m) => m['is_online'] == true)
        .length;
    final visible = _entries.visibleFor(FamilyEntryScope.familyPage);
    final primary = visible
        .where((id) => !FamilyEntryCatalog.familyPageMore.contains(id))
        .toList(growable: false);
    final more = visible
        .where((id) => FamilyEntryCatalog.familyPageMore.contains(id))
        .toList(growable: false);
    final panelMode = _panel == FamilyEntryCatalog.subs &&
            visible.contains(FamilyEntryCatalog.subs)
        ? FamilyEntryCatalog.subs
        : (_panel == FamilyEntryCatalog.certs &&
                visible.contains(FamilyEntryCatalog.certs)
            ? FamilyEntryCatalog.certs
            : '');

    return Scaffold(
      endDrawer: _buildMembersEndDrawer(context, s),
      appBar: AppBar(
        leading: widget.onOpenDrawer != null
            ? IconButton(
                icon: const Icon(Icons.menu),
                onPressed: widget.onOpenDrawer,
              )
            : null,
        title: const Text('家庭共享空间'),
        actions: [
          // v1.9 O2：顶栏成员入口改为紧凑「图标 + 数字徽标」，不再贴边裁切；
          // 完整文案放进 Tooltip / Semantics，窄屏也不会溢出。
          Builder(
            builder: (ctx) => Tooltip(
              message: '成员($onlineCount在线)',
              child: Semantics(
                button: true,
                label: '成员($onlineCount在线)',
                child: TextButton(
                  key: const ValueKey('family-members-entry'),
                  onPressed: () => Scaffold.of(ctx).openEndDrawer(),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Badge(
                    backgroundColor: onlineCount > 0
                        ? const Color(0xFF10B981)
                        : Colors.grey,
                    textColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    label: Text(
                      '$onlineCount',
                      maxLines: 1,
                      style: const TextStyle(fontSize: 10, height: 1.0),
                    ),
                    child: const Icon(Icons.group_outlined, size: 24),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
      // v2.3：加号绑定当前展开的分区（证件保单默认 / 更多里的订阅），长按保留全部新增方式。
      floatingActionButton: !s.isConfigured
          ? null
          : Semantics(
              button: true,
              label: panelMode == 'subs' ? '新增周期订阅（长按更多）' : '新增证件/保单（长按更多）',
              child: GestureDetector(
                key: const ValueKey('family-fab'),
                onLongPress: () => _showFamilyAddSheet(context),
                child: FloatingActionButton(
                  onPressed: panelMode == 'subs' ? _addSubDialog : _addCertDialog,
                  child: const Icon(Icons.add),
                ),
              ),
            ),
      body: RefreshIndicator(
        onRefresh: s.syncAll,
        child: ListView(
          key: const ValueKey('family_scroll'),
          padding: const EdgeInsets.only(bottom: 96),
          children: [
          // v2.5.8：顶部改为清爽克制的「我们的小家」成员概览卡（不再把聊天记录铺在首页顶部插画里）
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 10, kGapPage, 6),
            child: Builder(
              builder: (ctx) {
                final cs = Theme.of(ctx).colorScheme;
                final isDark = Theme.of(ctx).brightness == Brightness.dark;
                return Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: isDark
                          ? [
                              Color.alphaBlend(cs.primary.withValues(alpha: 0.24), cs.surfaceContainerLow),
                              cs.surfaceContainerLow,
                            ]
                          : [
                              cs.primaryContainer.withValues(alpha: 0.65),
                              cs.surfaceContainerLow,
                            ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.35),
                    ),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () => Scaffold.of(ctx).openEndDrawer(),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 14, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '我们的小家',
                                      style: TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w800,
                                        color: cs.onSurface,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${s.familyMembers.length} 位家庭成员 · $onlineCount 人在线',
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.surface.withValues(alpha: isDark ? 0.45 : 0.85),
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  '成员空间 ›',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: cs.primary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (s.familyMembers.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Row(
                              children: <Widget>[
                                for (final m in s.familyMembers.take(5))
                                  Padding(
                                    padding: const EdgeInsets.only(right: 10),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Badge(
                                          isLabelVisible: m['is_online'] == true,
                                          backgroundColor: const Color(0xFF10B981),
                                          child: MemberAvatar(
                                            name: (m['name'] ?? '家').toString(),
                                            avatarUrl: (m['avatar_url'] ?? '').toString().trim(),
                                            state: s,
                                            radius: 19,
                                            backgroundColor: cs.primaryContainer,
                                            foregroundColor: cs.primary,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        SizedBox(
                                          width: 44,
                                          child: Text(
                                            (m['name'] ?? '家人').toString(),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: cs.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          // 独立清爽的「家庭聊天」功能入口卡（归入入口区，不再占据首页顶部大插画）
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 2, kGapPage, 4),
            child: Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('family-entry-chat'),
                onTap: _openChat,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.chat_bubble_outline_rounded,
                          size: 20,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '家庭聊天',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _chatEntrySubtitle(s),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          // 家庭协作与计划固定入口：把八项协作能力收在一处，不参与「家庭入口」的排序与显隐。
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 0, kGapPage, 4),
            child: Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('family_plan_entry'),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => FamilyPlanHubPage(state: s),
                  ),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          Icons.event_note_outlined,
                          size: 20,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              '家庭协作与计划',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '采购与小票核对 · 共同空闲 · 家庭任务 · 每周待决定 · 出行准备 · 财务与售后',
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.35,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right_rounded,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 4, kGapPage, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '家庭入口',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton.icon(
                  key: const ValueKey('family-entries-edit'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                  onPressed: _showEntriesSheet,
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('排序/显隐'),
                ),
              ],
            ),
          ),
          // 主入口：协作、足迹、证件保单（按人排序/显隐）。
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 0, kGapPage, 0),
            child: _entryGroup(primary, s, panelMode),
          ),
          // 「更多」：订阅与其他模块（默认折叠在更多里，仍可一键展开）。
          if (more.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(kGapPage, 2, kGapPage, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 4, bottom: 2),
                    child: Text(
                      '更多',
                      key: const ValueKey('family-more-label'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  _entryGroup(more, s, panelMode),
                ],
              ),
            ),
          if (panelMode.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(kGapPage, 2, kGapPage, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      panelMode == 'subs'
                          ? '家庭周期订阅（${s.subscriptions.length}）'
                          : '证件保单（${s.certificates.length}）',
                      key: const ValueKey('family-panel-title'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Theme.of(context).colorScheme.onSurface,
                      ),
                    ),
                  ),
                  TextButton(
                    key: const ValueKey('family-panel-close'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                    ),
                    onPressed: () => setState(() => _panel = ''),
                    child: const Text('收起'),
                  ),
                ],
              ),
            ),
          if (panelMode.isEmpty)
            Padding(
              key: const ValueKey('family-panel-empty'),
              padding: const EdgeInsets.all(16),
              child: Text(
                '点上方入口展开「证件保单」，或在「更多」里打开「家庭周期订阅」',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            )
          else
            panelMode == 'subs' ? _buildSubs(s) : _buildCerts(s),
          ],
        ),
      ),
    );
  }

  /// v2.3：家庭页可排序/显隐的入口卡（聊天固定首位，不在此列）。
  Widget _entryGroup(List<String> ids, AppState s, String panel) {
    if (ids.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(builder:(ctx,c){
      final two=c.maxWidth>=300&&MediaQuery.textScalerOf(ctx).scale(12)<16;
      Widget tile(String id)=>Card(clipBehavior:Clip.antiAlias,margin:EdgeInsets.zero,child:_buildFamilyEntryCard(id,s,panel,compact:two&&!(ids.length.isOdd&&id==ids.last)));
      return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        for(int i=0;i<ids.length;i+=two?2:1)...[
          if(i>0)const SizedBox(height:8),
          if(two&&i+1<ids.length)
            IntrinsicHeight(child:Row(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
              Expanded(child:tile(ids[i])),const SizedBox(width:8),Expanded(child:tile(ids[i+1])),
            ]))
          else tile(ids[i]),
        ]
      ]);
    });
  }

  Widget _entry({required Key key, required VoidCallback onTap, required Widget child}) =>
      InkWell(key: key, onTap: onTap, child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9), child: child,
      ));

  Widget _buildFamilyEntryCard(String id, AppState s, String panel,{required bool compact}) {
    switch (id) {
      case FamilyEntryCatalog.hub:
        return _entry(
          key: const ValueKey('family-entry-hub'),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => FamilyHubPage(state: s)),
          ),
          child: _buildEntryRow(
            context, compact:compact,
            icon: Icons.diversity_3_outlined,
            title: '家庭协作',
            subtitle: '购物 · 家务 · 纪念日 · 用药',
          ),
        );
      case FamilyEntryCatalog.trips:
        return _entry(
          key: const ValueKey('family-entry-trips'),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => TravelPage(state: s)),
          ),
          child: _buildEntryRow(
            context, compact:compact,
            icon: Icons.flight_takeoff_outlined,
            title: '足迹',
            subtitle: _tripStatLine(s),
          ),
        );
      case FamilyEntryCatalog.certs:
        final open = panel == 'certs';
        return _entry(
          key: const ValueKey('family-entry-certs'),
          onTap: () => setState(() => _panel = open ? '' : 'certs'),
          child: _buildEntryRow(
            context, compact:compact,
            icon: Icons.badge_outlined,
            title: '证件保单',
            subtitle: '${s.certificates.length} 项 · ${open ? '已展开，点按收起' : '点按展开到期提醒'}',
          ),
        );
      case FamilyEntryCatalog.subs:
        final open = panel == 'subs';
        return _entry(
          key: const ValueKey('family-entry-subs'),
          onTap: () => setState(() => _panel = open ? '' : 'subs'),
          child: _buildEntryRow(
            context, compact:compact,
            icon: Icons.subscriptions_outlined,
            title: '家庭周期订阅',
            subtitle: '${s.subscriptions.length} 项 · ${open ? '已展开，点按收起' : '下次扣费前提醒'}',
          ),
        );
      case FamilyEntryCatalog.assets:
        return _entry(
          key: const ValueKey('family-entry-assets'),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => AssetsDepreciationPage(state: s),
            ),
          ),
          child: _buildEntryRow(
            context, compact:compact,
            icon: Icons.devices_other_outlined,
            title: '大件资产折旧',
            subtitle: '家具家电等按月折旧',
          ),
        );
      default:
        return const SizedBox.shrink();
    }
  }

  /// 页头入口卡的一行：图标 + 标题/副标题 + 右箭头。
  Widget _buildEntryRow(
    BuildContext context, {
    required bool compact,
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final cs = Theme.of(context).colorScheme;
      if(compact)return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(children:[Icon(icon,color:cs.primary,size:19),const SizedBox(width:5),Expanded(child:Text(title,style:const TextStyle(fontWeight:FontWeight.bold,fontSize:13)))]),
        const SizedBox(height:4),Text(subtitle,style:TextStyle(color:cs.onSurfaceVariant,fontSize:11.5)),
      ]);
    return Row(
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: cs.primaryContainer.withValues(alpha: 0.6),
            borderRadius: BorderRadius.circular(kRadiusControl),
          ),
          child: Icon(icon, color: cs.primary, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
      ],
    );
  }

  /// 足迹入口卡副标题：已点亮省份数 / 城市数（复用足迹页「全家」同一套口径）。
  String _tripStatLine(AppState s) => familyTripStatLine(
        s.trips,
        currentMemberId: s.currentMember?['id']?.toString(),
      );

  Widget _emptyPanel({required String title,required String message,required String actionLabel,required VoidCallback onAction})=>
    Padding(padding:const EdgeInsets.fromLTRB(16,0,86,4),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text(title,style:Theme.of(context).textTheme.titleSmall),
      Text(message,style:Theme.of(context).textTheme.bodySmall),
      TextButton.icon(onPressed:onAction,icon:const Icon(Icons.add,size:16),label:Text(actionLabel))
    ]));
  Widget _buildSubs(AppState s) {
    if (s.subscriptions.isEmpty) {
      return _emptyPanel(
        title: '暂无家庭周期订阅',
        message: '记录会员、房租等周期支出，下次扣费前提醒',
        actionLabel: '新增订阅',
        onAction: () => _addSubDialog(),
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 16),
      itemCount: s.subscriptions.length,
      itemBuilder: (_, i) {
        final sub = s.subscriptions[i];
        final d = DateTime.tryParse(
          (sub['next_billing_date'] ?? '').toString(),
        );
        final days = d == null ? null : d.difference(today).inDays;
        final remind = (sub['remind_days_before'] as num?)?.toInt() ?? 3;
        final isDueSoon = days != null && days <= remind;
        final badgeColor = days == null
            ? Colors.grey
            : (days <= 0
                  ? Colors.red
                  : (isDueSoon ? Colors.orange : Colors.teal));
        final badgeText = days == null
            ? ''
            : (days < 0
                  ? '已逾期 ${-days} 天'
                  : (days == 0 ? '今日扣费' : '剩 $days 天'));

        return Card(
          color: isDueSoon ? Colors.orange.withValues(alpha: 0.08) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.subscriptions_outlined,
                      color: badgeColor,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${sub['name']} · ¥${sub['amount']}',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    if (badgeText.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: badgeColor.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          badgeText,
                          style: TextStyle(
                            fontSize: 11,
                            color: badgeColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '下次扣费：${sub['next_billing_date']}（${sub['billing_cycle']}）',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.grey,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: () async {
                        try {
                          final saved = await s.renewSubscriptionToLedger(sub);
                          if (!saved) {
                            if (context.mounted)
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已处理，无需再次记账')),
                              );
                            return;
                          }
                        } catch (e) {
                          if (context.mounted)
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('记账未完成，请检查服务端版本与金额：$e')),
                            );
                          return;
                        }
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '已将「${sub['name']}」记入个人账本，并顺延下个扣费日',
                              ),
                            ),
                          );
                        }
                      },
                      icon: const Icon(Icons.receipt_long, size: 16),
                      label: const Text('续费记账'),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () =>
                          s.deleteItem('subscriptions', sub['id'].toString()),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildCerts(AppState s) {
    if (s.certificates.isEmpty) {
      return _emptyPanel(
        title: '暂无证件/保单到期提醒',
        message: '把护照、驾照、保单放进来，到期前分级提醒',
        actionLabel: '添加证件',
        onAction: () => _addCertDialog(),
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 16),
      itemCount: s.certificates.length,
      itemBuilder: (_, i) {
        final c = s.certificates[i];
        final d = DateTime.tryParse((c['expiry_date'] ?? '').toString());
        final days = d == null ? null : d.difference(today).inDays;
        // 证件分级预警：≤7天红、≤30天橙、≤90天黄、其余青绿
        final Color levelColor;
        final String levelText;
        if (days == null) {
          levelColor = Colors.grey;
          levelText = '';
        } else if (days < 0) {
          levelColor = Colors.red;
          levelText = '已过期 ${-days} 天';
        } else if (days <= 7) {
          levelColor = Colors.red;
          levelText = '紧急 · 剩 $days 天';
        } else if (days <= 30) {
          levelColor = Colors.deepOrange;
          levelText = '临期 · 剩 $days 天';
        } else if (days <= 90) {
          levelColor = Colors.amber.shade800;
          levelText = '关注 · 剩 $days 天';
        } else {
          levelColor = Colors.teal;
          levelText = '剩 $days 天';
        }

        return Card(
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: levelColor.withValues(alpha: 0.14),
              child: Icon(Icons.badge_outlined, color: levelColor),
            ),
            title: Text(c['name']?.toString() ?? ''),
            subtitle: Text(
              '到期日：${c['expiry_date']}（提前 ${c['remind_days_before'] ?? 30} 天提醒）',
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (levelText.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: levelColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      levelText,
                      style: TextStyle(
                        fontSize: 11,
                        color: levelColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () =>
                      s.deleteItem('certificates', c['id'].toString()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

}

/// 完整版「日常与远方」家庭页温馨小屋插画背景（浅青天 + 暖日 + 绿坡 + 三座红顶小屋）。
class _FamilyHeroArtPainter extends CustomPainter {
  const _FamilyHeroArtPainter({required this.dark,required this.tint});
  final Color tint;

  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;

    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h),
      Paint()..color = Color.lerp(dark?const Color(0xff141518):const Color(0xffFFFFFA),tint,dark ? .16 : .12)!,
    );
    // 暖橙太阳
    canvas.drawCircle(
      Offset(w * 0.72, h * 0.36),
      (h * 0.17).clamp(18.0, 28.0),
      Paint()..color = dark ? const Color(0xFFD5A66C) : const Color(0xFFF5BD78),
    );
    // 柔和草坡
    final hill = Path()
      ..moveTo(0, h * 0.85)
      ..quadraticBezierTo(w * 0.42, h * 0.64, w, h * 0.70)
      ..lineTo(w, h)
      ..lineTo(0, h)
      ..close();
    canvas.drawPath(
      hill,
      Paint()..color = Color.lerp(dark?const Color(0xff141518):const Color(0xffFFFFFA),tint,dark ? .32 : .40)!,
    );
    // 三座红顶小屋
    final houseX = <double>[w * 0.59, w * 0.72, w * 0.85];
    final houseY = <double>[h * 0.57, h * 0.50, h * 0.57];
    final hw = (w * 0.11).clamp(32.0, 44.0);
    final hh = (h * 0.25).clamp(34.0, 46.0);
    for (var i = 0; i < 3; i++) {
      final x = houseX[i];
      final y = houseY[i];
      // 屋身
      canvas.drawRect(
        Rect.fromLTWH(x, y, hw, hh),
        Paint()..color = dark ? const Color(0xFF423D36) : const Color(0xFFFFF4DC),
      );
      // 红棕三角屋顶
      final roof = Path()
        ..moveTo(x - 4, y)
        ..lineTo(x + hw * 0.5, y - hh * 0.42)
        ..lineTo(x + hw + 4, y)
        ..close();
      canvas.drawPath(
        roof,
        Paint()..color = dark ? const Color(0xFF8A5440) : const Color(0xFFB36B50),
      );
      // 门
      canvas.drawRect(
        Rect.fromLTWH(x + hw * 0.35, y + hh * 0.34, hw * 0.28, hh * 0.66),
        Paint()..color = tint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _FamilyHeroArtPainter old) => old.dark != dark || old.tint!=tint;
}
