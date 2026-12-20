import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/app_state.dart';
import '../utils/recognize_fields.dart';
import '../widgets/recognize_fill_button.dart';

/// 个人扩展中心（P2）：心愿单（价格跟踪与一键购入转记账） + 成绩/GPA（仅自己可见）
class PersonalExtrasPage extends StatefulWidget {
  final AppState state;
  final int initialTab;
  const PersonalExtrasPage({
    super.key,
    required this.state,
    this.initialTab = 0,
  });

  @override
  State<PersonalExtrasPage> createState() => _PersonalExtrasPageState();
}

class _PersonalExtrasPageState extends State<PersonalExtrasPage> {
  late int _tab;
  String? _semester;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
  }

  double _scoreToGpa(double score) {
    if (score >= 90) return 4.0;
    if (score >= 85) return 3.7;
    if (score >= 82) return 3.3;
    if (score >= 78) return 3.0;
    if (score >= 75) return 2.7;
    if (score >= 72) return 2.3;
    if (score >= 68) return 2.0;
    if (score >= 64) return 1.5;
    if (score >= 60) return 1.0;
    return 0.0;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Text(
            _tab == 0 ? '个人心愿单' : (_tab == 1 ? '成绩与 GPA（仅自己）' : '快递包裹追踪'),
          ),
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _tab == 0
              ? _addWishlistDialog
              : (_tab == 1 ? _addGradeDialog : _addPackageDialog),
          icon: const Icon(Icons.add),
          label: Text(_tab == 0 ? '加心愿' : (_tab == 1 ? '录成绩' : '记快递')),
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: SegmentedButton<int>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: 0, label: Text('心愿单')),
                  ButtonSegment(value: 1, label: Text('成绩/GPA')),
                  ButtonSegment(value: 2, label: Text('快递包裹')),
                ],
                selected: {_tab},
                onSelectionChanged: (v) => setState(() => _tab = v.first),
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: s.syncAll,
                child: _tab == 0
                    ? _buildWishlist(s)
                    : (_tab == 1 ? _buildGrades(s) : _buildPackages(s)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWishlist(AppState s) {
    if (s.wishlist.isEmpty) {
      return const Center(child: Text('心愿单为空，点右下角记录想买的好物与心理价位'));
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.wishlist.length,
      itemBuilder: (_, i) {
        final item = s.wishlist[i];
        final cur = (item['current_price'] as num?)?.toDouble();
        final target = (item['target_price'] as num?)?.toDouble();
        final status = (item['status'] ?? 'watching').toString();
        final hitTarget =
            status == 'watching' &&
            cur != null &&
            target != null &&
            cur <= target;

        return Card(
          color: hitTarget ? Colors.green.withValues(alpha: 0.10) : null,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        (item['title'] ?? '').toString(),
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          decoration: status == 'bought'
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                      ),
                    ),
                    if (hitTarget)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.green.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: const Text(
                          '已到目标价!',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.green,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      )
                    else if (status == 'bought')
                      const Chip(
                        label: Text('已购入', style: TextStyle(fontSize: 11)),
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '现价：${cur != null ? '¥${cur.toStringAsFixed(1)}' : '未填'}  ·  目标价：${target != null ? '¥${target.toStringAsFixed(1)}' : '未填'}'
                  '${(item['platform'] ?? '').toString().isNotEmpty ? '  ·  ${item['platform']}' : ''}',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                Row(
                  children: [
                    if (status == 'watching') ...[
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => _updatePriceDialog(item),
                        child: const Text('改现价'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () async {
                          try {
                            final saved = await s.buyWishlistToLedger(item);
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
                                  '已将「${item['title']}」标记购入并记入个人账本',
                                ),
                              ),
                            );
                          }
                        },
                        child: const Text('已买转记账'),
                      ),
                    ],
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () =>
                          s.deleteItem('wishlist', item['id'].toString()),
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

  Widget _buildGrades(AppState s) {
    double totalCredit = 0;
    double weightedScore = 0;
    double weightedGpa = 0;
    final semesters = s.grades
        .map((g) => g['semester']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toSet();
    final selected = semesters.contains(_semester) ? _semester : null;
    final grades = s.grades.where(
      (g) => selected == null || g['semester'] == selected,
    );
    for (final g in grades) {
      final score = (g['score'] as num?)?.toDouble() ?? 0;
      final credit = (g['credit'] as num?)?.toDouble() ?? 0;
      totalCredit += credit;
      weightedScore += score * credit;
      weightedGpa += _scoreToGpa(score) * credit;
    }
    final avgScore = totalCredit > 0 ? weightedScore / totalCredit : 0.0;
    final avgGpa = totalCredit > 0 ? weightedGpa / totalCredit : 0.0;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      children: [
        Wrap(
          spacing: 6,
          children: [
            for (final term in <String?>[null, ...semesters])
              ChoiceChip(
                label: Text(term ?? '全部学期'),
                selected: term == selected,
                onSelected: (_) => setState(() => _semester = term),
              ),
          ],
        ),
        const ExpansionTile(
          title: Text('绩点换算规则'),
          children: [
            Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                '按学分加权。分数下限与绩点：90→4.0，85→3.7，82→3.3，78→3.0，75→2.7，72→2.3，68→2.0，64→1.5，60→1.0，低于60为0。以学校规则为准。',
              ),
            ),
          ],
        ),
        Card(
          color: Theme.of(context).colorScheme.primaryContainer
              .withValues(alpha: 0.45),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Column(
                  children: [
                    const Text('加权平均分', style: TextStyle(fontSize: 12)),
                    Text(
                      avgScore.toStringAsFixed(2),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ],
                ),
                Column(
                  children: [
                    const Text('标准 4.0 GPA', style: TextStyle(fontSize: 12)),
                    Text(
                      avgGpa.toStringAsFixed(3),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ],
                ),
                Column(
                  children: [
                    const Text('已修总学分', style: TextStyle(fontSize: 12)),
                    Text(
                      totalCredit.toStringAsFixed(1),
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (grades.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: 48),
            child: Center(child: Text('暂无成绩记录，仅本人可见，点右下角录入')),
          )
        else
          ...grades.map((g) {
            final score = (g['score'] as num?)?.toDouble() ?? 0;
            final credit = (g['credit'] as num?)?.toDouble() ?? 0;
            return Card(
              child: ListTile(
                title: Text('${g['course_name']}'),
                subtitle: Text(
                  '${g['semester'] ?? ''} · 学分 $credit · 绩点 ${_scoreToGpa(score).toStringAsFixed(1)}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      score.toStringAsFixed(
                        score.truncateToDouble() == score ? 0 : 1,
                      ),
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: score >= 85
                            ? Colors.green
                            : (score < 60 ? Colors.red : null),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      onPressed: () =>
                          s.deleteItem('grades', g['id'].toString()),
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Future<void> _addWishlistDialog() async {
    final titleCtrl = TextEditingController();
    final curCtrl = TextEditingController();
    final targetCtrl = TextEditingController();
    final platCtrl = TextEditingController();
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('新增心愿单物品'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'wishlist',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(titleCtrl, pickField(f, 'title'));
                      fillTextIfPresent(platCtrl, pickField(f, 'platform'));
                      fillTextIfPresent(
                        curCtrl,
                        pickField(f, 'current_price'),
                      );
                      fillTextIfPresent(
                        targetCtrl,
                        pickField(f, 'target_price'),
                      );
                      setS(() {
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '商品名称'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: curCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '当前价格（元）'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: targetCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '目标提醒价（元）'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: platCtrl,
                  decoration: const InputDecoration(
                    labelText: '平台（如 京东/淘宝/拼多多）',
                  ),
                ),
              ],
            ),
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
    if (ok == true && titleCtrl.text.trim().isNotEmpty) {
      await widget.state.addWishlistItem(
        title: titleCtrl.text,
        platform: platCtrl.text,
        currentPrice: double.tryParse(curCtrl.text),
        targetPrice: double.tryParse(targetCtrl.text),
      );
    }
  }

  Future<void> _updatePriceDialog(Map<String, dynamic> item) async {
    final ctrl = TextEditingController(text: '${item['current_price'] ?? ''}');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('更新「${item['title']}」现价'),
        content: TextField(
          controller: ctrl,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: '最新价格（元）'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('更新'),
          ),
        ],
      ),
    );
    final val = double.tryParse(ctrl.text.trim());
    if (ok == true && val != null && val > 0) {
      await widget.state.updateWishlistPrice(item, val);
    }
  }

  Widget _buildPackages(AppState s) {
    if (s.packages.isEmpty) {
      return const Center(child: Text('暂无快递包裹记录，点右下角添加单号'));
    }
    const statusMap = {
      'in_transit': ('运输中', Colors.blue),
      'pickup': ('待取件', Colors.orange),
      'delivered': ('已签收', Colors.green),
    };
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      itemCount: s.packages.length,
      itemBuilder: (_, i) {
        final p = s.packages[i];
        final st = (p['status'] ?? 'in_transit').toString();
        final meta = statusMap[st] ?? ('运输中', Colors.blue);
        final no = (p['tracking_no'] ?? '').toString();
        return Card(
          child: ListTile(
            leading: CircleAvatar(
              backgroundColor: meta.$2.withValues(alpha: 0.14),
              child: Icon(Icons.local_shipping_outlined, color: meta.$2),
            ),
            title: Text(
              '${p['title']}${(p['carrier'] ?? '').toString().isNotEmpty ? ' · ${p['carrier']}' : ''}',
            ),
            subtitle: Text(
              '单号：$no${(p['notes'] ?? '').toString().isNotEmpty ? '\n${p['notes']}' : ''}',
            ),
            onTap: () => _trackAndShowDetail(p),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '主动查最新物流',
                  icon: const Icon(Icons.radar, size: 20),
                  onPressed: () => _trackAndShowDetail(p),
                ),
                ActionChip(
                  label: Text(
                    meta.$1,
                    style: TextStyle(fontSize: 11, color: meta.$2),
                  ),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    final next = st == 'in_transit'
                        ? 'pickup'
                        : (st == 'pickup' ? 'delivered' : 'in_transit');
                    s.updatePackageStatus(p, next);
                  },
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => s.deleteItem('packages', p['id'].toString()),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _trackAndShowDetail(Map<String, dynamic> pkg) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      const SnackBar(
        content: Text('正在主动识别快递并抓取最新物流…'),
        duration: Duration(seconds: 2),
      ),
    );
    try {
      final res = await widget.state.refreshPackageTracking(pkg);
      if (!mounted) return;
      final traces = (res['traces'] as List<dynamic>? ?? [])
          .cast<Map<String, dynamic>>();
      final queryUrl = (res['query_url'] ?? '').toString();
      final no = (pkg['tracking_no'] ?? '').toString();
      await showModalBottomSheet(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${pkg['title']} · ${(res['carrier'] ?? '').toString().isNotEmpty ? res['carrier'] : '自动识别'}',
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  '单号：$no',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const Divider(height: 16),
                if (traces.isEmpty)
                  Text((res['latest_info'] ?? '暂无公开轨迹').toString())
                else
                  ...traces.map(
                    (t) => Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        '• ${t['time']}  ${t['context']}',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: no));
                        Navigator.pop(ctx);
                        messenger.showSnackBar(
                          SnackBar(content: Text('已复制单号：$no')),
                        );
                      },
                      icon: const Icon(Icons.copy, size: 16),
                      label: const Text('复制单号'),
                    ),
                    const SizedBox(width: 8),
                    if (queryUrl.isNotEmpty)
                      FilledButton.tonalIcon(
                        onPressed: () async {
                          final u = Uri.tryParse(queryUrl);
                          if (u != null && await canLaunchUrl(u)) {
                            await launchUrl(
                              u,
                              mode: LaunchMode.externalApplication,
                            );
                          }
                        },
                        icon: const Icon(Icons.open_in_new, size: 16),
                        label: const Text('快递100详情'),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('查单失败：$e')));
      }
    }
  }

  Future<void> _addPackageDialog() async {
    final titleCtrl = TextEditingController();
    final carrierCtrl = TextEditingController();
    final noCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    final aiWarnings = <String>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('记录快递包裹（自动查单）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  hint: '请核对单号是否正确，核对后保存',
                  warnings: aiWarnings,
                  button: RecognizeFillButton(
                    kind: 'package',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      final title = pickField(f, 'title');
                      final trackingNo = pickField(f, 'tracking_no');
                      final pickupCode = pickField(f, 'pickup_code');
                      // 只识别到单号时给个默认物品名（保存要求标题非空）；
                      // 用户已手填标题则保留。
                      if (title.isEmpty &&
                          trackingNo.isNotEmpty &&
                          titleCtrl.text.trim().isEmpty) {
                        titleCtrl.text = '快递包裹';
                      }
                      fillTextIfPresent(titleCtrl, title);
                      fillTextIfPresent(noCtrl, trackingNo);
                      fillTextIfPresent(carrierCtrl, pickField(f, 'carrier'));
                      if (pickupCode.isNotEmpty) {
                        notesCtrl.text = mergePickupCode(
                          notesCtrl.text,
                          pickupCode,
                        );
                      }
                      setS(() {
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: '物品名称（如：新耳机）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: noCtrl,
                  decoration: const InputDecoration(
                    labelText: '快递单号（保存后自动识别公司并查物流）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: carrierCtrl,
                  decoration: const InputDecoration(
                    labelText: '快递公司（可留空自动识别）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: notesCtrl,
                  decoration: const InputDecoration(
                    labelText: '取件码/备注（选填）',
                  ),
                ),
              ],
            ),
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
    if (ok == true &&
        titleCtrl.text.trim().isNotEmpty &&
        noCtrl.text.trim().isNotEmpty) {
      await widget.state.addPackage(
        title: titleCtrl.text,
        carrier: carrierCtrl.text,
        trackingNo: noCtrl.text,
        notes: notesCtrl.text,
      );
    }
  }

  Future<void> _addGradeDialog() async {
    final nameCtrl = TextEditingController();
    final scoreCtrl = TextEditingController();
    final creditCtrl = TextEditingController(text: '3');
    final semCtrl = TextEditingController(text: '2026秋');
    final aiWarnings = <String>[];
    var recognizedItems = <Map<String, String>>[];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('录入课程成绩（仅自己可见）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecognizeFillHeader(
                  warnings: aiWarnings,
                  note: recognizedItems.length > 1
                      ? '已识别 ${recognizedItems.length} 门课程，保存时一并导入，'
                            '多门以识别结果为准（修改下方输入框不影响批量导入）'
                      : '',
                  button: RecognizeFillButton(
                    kind: 'grade',
                    client: widget.state.client,
                    onFilled: (outcome) async {
                      if (!ctx.mounted) return;
                      final f = outcome.fields;
                      fillTextIfPresent(nameCtrl, pickField(f, 'course_name'));
                      fillTextIfPresent(scoreCtrl, pickField(f, 'score'));
                      fillTextIfPresent(creditCtrl, pickField(f, 'credit'));
                      fillTextIfPresent(semCtrl, pickField(f, 'semester'));
                      setS(() {
                        recognizedItems = outcome.items;
                        aiWarnings
                          ..clear()
                          ..addAll(outcome.warnings);
                      });
                    },
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '课程名称'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: scoreCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '百分制成绩（如 92）',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: creditCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '学分（如 4.0）'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: semCtrl,
                  decoration: const InputDecoration(
                    labelText: '学期（如 2026秋）',
                  ),
                ),
              ],
            ),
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
    if (ok != true) return;

    // 多门成绩：按识别明细逐门校验导入（等级制缺少分数/学分的行跳过并汇总提示）
    if (recognizedItems.length > 1) {
      final drafts = validGradeRows(
        RecognizeOutcome(items: recognizedItems),
        fallbackSemester: semCtrl.text,
      );
      if (drafts.isNotEmpty) {
        var imported = 0;
        var failed = 0;
        for (final g in drafts) {
          try {
            await widget.state.addGrade(
              courseName: g.courseName,
              score: g.score,
              credit: g.credit,
              semester: g.semester,
            );
            imported++;
          } catch (_) {
            // 单门写入失败不影响其余课程，最后统一汇总
            failed++;
          }
        }
        final invalid = recognizedItems.length - drafts.length;
        final String msg;
        if (imported == 0) {
          msg = '导入失败，请稍后重试或手动填写';
        } else if (invalid == 0 && failed == 0) {
          msg = '已导入 $imported 门课程';
        } else if (failed == 0) {
          msg = '已导入 $imported 门，$invalid 门因缺少分数/学分未导入';
        } else {
          msg = '已导入 $imported 门，${invalid + failed} 门未导入（缺少分数/学分或保存失败）';
        }
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(msg)));
        }
        return;
      }
      // 识别明细全部无效：退回用当前输入框内容按原逻辑保存
    }

    final sc = double.tryParse(scoreCtrl.text.trim());
    final cr = double.tryParse(creditCtrl.text.trim());
    if (nameCtrl.text.trim().isNotEmpty &&
        sc != null &&
        cr != null) {
      await widget.state.addGrade(
        courseName: nameCtrl.text,
        score: sc,
        credit: cr,
        semester: semCtrl.text,
      );
    }
  }
}
