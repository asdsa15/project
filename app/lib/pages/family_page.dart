import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../data/china_region_tree.dart';
import '../services/app_state.dart';
import '../theme/tokens.dart';
import '../utils/footprint.dart';
import '../utils/time_format.dart';
import '../widgets/common/common.dart';
import 'assets_depreciation_page.dart';
import 'family_hub_page.dart';
import 'travel_page.dart';

/// Tab 3：家庭（全家共享空间：带图片的家庭留言板 / 周期订阅 / 证件保单；
/// 购物/家务/纪念日/用药收进「家庭协作」二级页，旅游足迹收进独立「足迹」页）
class FamilyPage extends StatefulWidget {
  final AppState state;
  final VoidCallback? onOpenDrawer;
  const FamilyPage({super.key, required this.state, this.onOpenDrawer});

  @override
  State<FamilyPage> createState() => _FamilyPageState();
}

class _FamilyPageState extends State<FamilyPage> {
  int _tab = 0; // 0=留言板, 1=订阅, 2=证件
  final _msgCtrl = TextEditingController();
  final _msgFocus = FocusNode();
  final _picker = ImagePicker();
  bool _sending = false;

  @override
  void dispose() {
    _msgCtrl.dispose();
    _msgFocus.dispose();
    super.dispose();
  }

  Future<void> _sendTextMessage() async {
    final text = _msgCtrl.text.trim();
    if (text.isEmpty) return;
    // 立即清空输入框：postFamilyMessage 会先乐观上屏，不等任何全量同步；
    // 这里也不再用 _sending 拦住下一条文字（_sending 仅表示图片上传中）。
    _msgCtrl.clear();
    try {
      await widget.state.postFamilyMessage(text);
    } catch (e) {
      if (!mounted) return;
      // 失败时把内容放回输入框（用户还没输入新内容时），方便直接重发。
      if (_msgCtrl.text.trim().isEmpty) _msgCtrl.text = text;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('发送失败：$e')));
    }
  }

  /// 选图或拍照 → 本地压缩至 1080px / 72% 质量(~100KB) → 上传到独立文件卷 /api/uploads → 发留言
  Future<void> _pickAndSendPhoto(ImageSource source) async {
    if (_sending) return;
    final file = await _picker.pickImage(
      source: source,
      maxWidth: 1080,
      maxHeight: 1080,
      imageQuality: 72,
    );
    if (file == null || !mounted) return;
    setState(() => _sending = true);
    final caption = _msgCtrl.text.trim();
    try {
      final bytes = await file.readAsBytes();
      final uploaded = await widget.state.client.uploadImage(
        base64Encode(bytes),
        mime: 'image/jpeg',
      );
      final url = uploaded['url']?.toString();
      await widget.state.postFamilyMessage(caption, imageUrl: url);
      // 上传期间用户若已改了输入框，不要清掉新内容。
      if (_msgCtrl.text.trim() == caption) _msgCtrl.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('发图失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// 乐观置顶/取消置顶；失败时 AppState 已回滚，这里只提示。
  Future<void> _togglePin(AppState s, Map<String, dynamic> m) async {
    try {
      await s.togglePinMessage(m);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('置顶操作失败：$e')));
    }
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

  void _previewImage(String url) {
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(12),
        child: InteractiveViewer(
          child: Image.network(
            widget.state.client.fullUrl(url),
            headers: widget.state.client.authHeaders,
            fit: BoxFit.contain,
          ),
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
                              CircleAvatar(
                                child: Text(
                                  name.isNotEmpty
                                      ? String.fromCharCode(name.runes.first)
                                      : '家',
                                ),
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
                                    setState(() => _tab = 0);
                                    final cur = _msgCtrl.text;
                                    final prefix =
                                        cur.isEmpty || cur.endsWith(' ')
                                        ? ''
                                        : ' ';
                                    _msgCtrl.text = '$cur$prefix@$name ';
                                    _msgCtrl.selection =
                                        TextSelection.fromPosition(
                                          TextPosition(
                                            offset: _msgCtrl.text.length,
                                          ),
                                        );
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
          Builder(
            builder: (ctx) => TextButton.icon(
              onPressed: () => Scaffold.of(ctx).openEndDrawer(),
              icon: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: onlineCount > 0
                      ? const Color(0xFF10B981)
                      : Colors.grey,
                  shape: BoxShape.circle,
                ),
              ),
              label: Text('成员($onlineCount在线)'),
            ),
          ),
        ],
      ),
      floatingActionButton: _tab == 0 || !s.isConfigured
          ? null
          : FloatingActionButton(
              onPressed: () => _showFamilyAddSheet(context),
              child: const Icon(Icons.add),
            ),
      body: Column(
        children: [
          // 页头入口卡：家庭协作（购物/家务/纪念日/用药）与独立「足迹」页
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 6, kGapPage, 2),
            child: Column(
              children: [
                AppCard(
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => FamilyHubPage(state: s)),
                  ),
                  child: _buildEntryRow(
                    context,
                    icon: Icons.diversity_3_outlined,
                    title: '家庭协作',
                    subtitle: '购物 · 家务 · 纪念日 · 用药',
                  ),
                ),
                AppCard(
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => TravelPage(state: s)),
                  ),
                  child: _buildEntryRow(
                    context,
                    icon: Icons.flight_takeoff_outlined,
                    title: '足迹',
                    subtitle: _tripStatLine(s.trips),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(kGapPage, 4, kGapPage, 6),
            child: SegmentedButton<int>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 0, label: Text('留言板')),
                ButtonSegment(value: 1, label: Text('订阅')),
                ButtonSegment(value: 2, label: Text('证件')),
              ],
              selected: {_tab},
              onSelectionChanged: (v) => setState(() => _tab = v.first),
            ),
          ),
          Expanded(
            child: _tab == 0
                ? _buildBoard(s)
                : RefreshIndicator(
                    onRefresh: s.syncAll,
                    child: _tab == 1 ? _buildSubs(s) : _buildCerts(s),
                  ),
          ),
        ],
      ),
    );
  }

  /// 页头入口卡的一行：图标 + 标题/副标题 + 右箭头。
  Widget _buildEntryRow(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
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

  /// 足迹入口卡副标题：已点亮省份数 / 城市数（复用足迹页同一套汇总口径）。
  String _tripStatLine(List<Map<String, dynamic>> trips) {
    final known = ChinaRegionTree.instance.provinces
        .map((p) => normalizeProvinceName(p.name))
        .toList(growable: false);
    final summary = summarizeTrips(trips, known);
    return '已点亮 ${summary.litProvinceCount} 省 · ${summary.cityCount} 城';
  }

  Future<void> _pickMentionMember() async {
    final members = widget.state.familyMembers;
    if (members.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('暂无可 @ 的家庭成员，请先同步')));
      return;
    }
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text(
                '选择要 @ 提醒的家人',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            ...members.map((m) {
              final name = (m['name'] ?? '').toString();
              return ListTile(
                leading: CircleAvatar(
                  radius: 16,
                  child: Text(
                    name.isNotEmpty
                        ? String.fromCharCode(name.runes.first)
                        : '家',
                  ),
                ),
                title: Text('@$name'),
                subtitle: Text(m['role'] == 'admin' ? '管理员' : '家庭成员'),
                onTap: () => Navigator.pop(ctx, name),
              );
            }),
          ],
        ),
      ),
    );
    if (chosen != null && chosen.isNotEmpty) {
      final cur = _msgCtrl.text;
      final prefix = cur.isEmpty || cur.endsWith(' ') ? '' : ' ';
      _msgCtrl.text = '$cur$prefix@$chosen ';
      _msgCtrl.selection = TextSelection.fromPosition(
        TextPosition(offset: _msgCtrl.text.length),
      );
    }
  }

  Widget _buildMentionText(BuildContext context, String text) {
    final cs = Theme.of(context).colorScheme;
    final pattern = RegExp(r'(@[^\s@，。！？,!?]{1,16})');
    final spans = <InlineSpan>[];
    int last = 0;
    for (final m in pattern.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      spans.add(
        TextSpan(
          text: m.group(1),
          style: TextStyle(color: cs.primary, fontWeight: FontWeight.bold),
        ),
      );
      last = m.end;
    }
    if (last < text.length) {
      spans.add(TextSpan(text: text.substring(last)));
    }
    return Text.rich(
      TextSpan(style: DefaultTextStyle.of(context).style, children: spans),
    );
  }

  Widget _buildBoard(AppState s) {
    final cs = Theme.of(context).colorScheme;
    final myId = s.currentMember?['id']?.toString();
    final myName = (s.currentMember?['name']?.toString() ?? '').trim();
    return Column(
      children: [
        Expanded(
          child: s.messages.isEmpty
              ? AppEmptyState(
                  icon: Icons.forum_outlined,
                  title: '还没有家庭留言',
                  message: '发句话或传张照片，让家人看见你的近况',
                  actionLabel: '写留言',
                  onAction: () => _msgFocus.requestFocus(),
                )
              : RefreshIndicator(
                  onRefresh: s.syncAll,
                  child: ListView.builder(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    itemCount: s.messages.length,
                    itemBuilder: (_, i) {
                      final m = s.messages[i];
                      final isMine = m['owner_id']?.toString() == myId;
                      final pinned = m['is_pinned'] == 1;
                      final imgUrl = m['image_url']?.toString();
                      final msgContent = m['content']?.toString() ?? '';
                      final mentionsMe =
                          myName.isNotEmpty && msgContent.contains('@$myName');
                      final author = (m['author_name']?.toString() ?? '家人')
                          .trim();
                      final avatarChar = author.isNotEmpty
                          ? String.fromCharCode(author.runes.first)
                          : '家';
                      // 服务端存 UTC，这里按本地时区显示（今天 HH:mm / 昨天 HH:mm / …）。
                      final timeLabel = formatMessageTime(m['created_at']);

                      final bubbleBg = isMine
                          ? cs.primary
                          : (Theme.of(context).brightness == Brightness.dark
                                ? const Color(0xFF1E293B)
                                : Colors.white);
                      final bubbleFg = isMine ? Colors.white : cs.onSurface;

                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: isMine
                              ? MainAxisAlignment.end
                              : MainAxisAlignment.start,
                          children: [
                            if (!isMine) ...[
                              CircleAvatar(
                                radius: 17,
                                backgroundColor: cs.primary.withValues(
                                  alpha: 0.14,
                                ),
                                child: Text(
                                  avatarChar,
                                  style: TextStyle(
                                    color: cs.primary,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Flexible(
                              child: Column(
                                crossAxisAlignment: isMine
                                    ? CrossAxisAlignment.end
                                    : CrossAxisAlignment.start,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      bottom: 3,
                                      left: 2,
                                      right: 2,
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (!isMine)
                                          Text(
                                            author,
                                            style: const TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w600,
                                              color: Colors.grey,
                                            ),
                                          ),
                                        if (!isMine) const SizedBox(width: 6),
                                        Text(
                                          timeLabel,
                                          style: const TextStyle(
                                            fontSize: 10,
                                            color: Colors.grey,
                                          ),
                                        ),
                                        if (pinned) ...[
                                          const SizedBox(width: 5),
                                          Icon(
                                            Icons.push_pin,
                                            size: 12,
                                            color: cs.primary,
                                          ),
                                        ],
                                        if (mentionsMe) ...[
                                          const SizedBox(width: 5),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1,
                                            ),
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFE11D48),
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: const Text(
                                              '提到了你',
                                              style: TextStyle(
                                                fontSize: 10,
                                                color: Colors.white,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                  GestureDetector(
                                    onLongPress: () {
                                      showModalBottomSheet(
                                        context: context,
                                        showDragHandle: true,
                                        builder: (ctx) => SafeArea(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              ListTile(
                                                leading: const Icon(
                                                  Icons.push_pin_outlined,
                                                ),
                                                title: Text(
                                                  pinned ? '取消置顶' : '置顶这条留言',
                                                ),
                                                onTap: () {
                                                  Navigator.pop(ctx);
                                                  _togglePin(s, m);
                                                },
                                              ),
                                              if (isMine || s.isAdmin)
                                                ListTile(
                                                  leading: const Icon(
                                                    Icons.delete_outline,
                                                    color: Colors.red,
                                                  ),
                                                  title: const Text(
                                                    '删除留言',
                                                    style: TextStyle(
                                                      color: Colors.red,
                                                    ),
                                                  ),
                                                  onTap: () {
                                                    Navigator.pop(ctx);
                                                    s.deleteItem(
                                                      'messages',
                                                      m['id'].toString(),
                                                    );
                                                  },
                                                ),
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                    child: Container(
                                      constraints: BoxConstraints(
                                        maxWidth:
                                            MediaQuery.of(context).size.width *
                                            0.74,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 14,
                                        vertical: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: bubbleBg,
                                        borderRadius: BorderRadius.only(
                                          topLeft: const Radius.circular(16),
                                          topRight: const Radius.circular(16),
                                          bottomLeft: Radius.circular(
                                            isMine ? 16 : 4,
                                          ),
                                          bottomRight: Radius.circular(
                                            isMine ? 4 : 16,
                                          ),
                                        ),
                                        border: isMine
                                            ? null
                                            : Border.all(
                                                color: pinned
                                                    ? cs.primary
                                                    : (mentionsMe
                                                          ? const Color(
                                                              0xFFE11D48,
                                                            )
                                                          : const Color(
                                                              0xFFE2E8F0,
                                                            )),
                                              ),
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (msgContent != '[图片]')
                                            DefaultTextStyle(
                                              style: TextStyle(
                                                color: bubbleFg,
                                                fontSize: 14.5,
                                                height: 1.4,
                                              ),
                                              child: isMine
                                                  ? Text(msgContent)
                                                  : _buildMentionText(
                                                      context,
                                                      msgContent,
                                                    ),
                                            ),
                                          if (imgUrl != null &&
                                              imgUrl.isNotEmpty)
                                            Padding(
                                              padding: EdgeInsets.only(
                                                top: msgContent != '[图片]'
                                                    ? 8
                                                    : 0,
                                              ),
                                              child: GestureDetector(
                                                onTap: () =>
                                                    _previewImage(imgUrl),
                                                child: ClipRRect(
                                                  borderRadius:
                                                      BorderRadius.circular(10),
                                                  child: Image.network(
                                                    s.client.fullUrl(imgUrl),
                                                    headers:
                                                        s.client.authHeaders,
                                                    height: 170,
                                                    width: double.infinity,
                                                    fit: BoxFit.cover,
                                                    errorBuilder: (_, _, _) =>
                                                        const Text('[图片加载失败]'),
                                                  ),
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (isMine) ...[
                              const SizedBox(width: 8),
                              CircleAvatar(
                                radius: 17,
                                backgroundColor: cs.primary,
                                child: Text(
                                  avatarChar,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    },
                  ),
                ),
        ),
        Material(
          color: Theme.of(context).brightness == Brightness.dark
              ? const Color(0xFF1E293B)
              : Colors.white,
          elevation: 2,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 10, 8),
              child: Row(
                children: [
                  PopupMenuButton<ImageSource>(
                    tooltip: '发送图片',
                    enabled: s.isConfigured && !_sending,
                    icon: Icon(
                      Icons.add_photo_alternate_outlined,
                      color: cs.primary,
                    ),
                    onSelected: _pickAndSendPhoto,
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: ImageSource.gallery,
                        child: Text('从相册选图（自动压缩）'),
                      ),
                      PopupMenuItem(
                        value: ImageSource.camera,
                        child: Text('拍照发送'),
                      ),
                    ],
                  ),
                  IconButton(
                    tooltip: '@ 提及家人',
                    icon: Icon(Icons.alternate_email, color: cs.primary),
                    onPressed: s.isConfigured && !_sending
                        ? _pickMentionMember
                        : null,
                  ),
                  Expanded(
                    child: TextField(
                      controller: _msgCtrl,
                      focusNode: _msgFocus,
                      minLines: 1,
                      maxLines: 3,
                      decoration: InputDecoration(
                        hintText: '发条家庭消息…（长按气泡可置顶/删除）',
                        filled: true,
                        fillColor:
                            Theme.of(context).brightness == Brightness.dark
                            ? const Color(0xFF0F172A)
                            : const Color(0xFFF1F5F9),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(22),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: s.isConfigured ? _sendTextMessage : null,
                    style: FilledButton.styleFrom(
                      shape: const CircleBorder(),
                      padding: const EdgeInsets.all(12),
                    ),
                    child: _sending
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.send, size: 18),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSubs(AppState s) {
    if (s.subscriptions.isEmpty) {
      return AppEmptyState(
        icon: Icons.subscriptions_outlined,
        title: '暂无家庭周期订阅',
        message: '记录会员、房租等周期支出，下次扣费前提醒',
        actionLabel: '新增订阅',
        onAction: () => _addSubDialog(),
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 84),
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
      return AppEmptyState(
        icon: Icons.badge_outlined,
        title: '暂无证件/保单到期提醒',
        message: '把护照、驾照、保单放进来，到期前分级提醒',
        actionLabel: '添加证件',
        onAction: () => _addCertDialog(),
      );
    }
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 84),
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
