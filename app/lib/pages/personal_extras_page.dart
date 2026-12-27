import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/ai_boundary_guard.dart';
import '../services/api_client.dart' show ApiException;
import '../services/app_state.dart';
import '../services/package_service.dart';
import '../services/vision_preprocess_service.dart';
import '../utils/carrier_detect.dart';
import '../utils/grade_parse.dart';
import '../utils/life_planner_utils.dart';
import '../utils/recognize_fields.dart';
import '../widgets/common/app_picker_fields.dart';
import '../widgets/recognize_fill_button.dart';
import 'medication_page.dart';
import '../features/pickup_cards/create_pickup_sheet.dart';
import '../features/pickup_cards/pickup_card_detail_sheet.dart';
import '../features/pickup_cards/pickup_cards_api.dart';
import '../features/pickup_cards/pickup_cards_models.dart';

/// 个人扩展中心（P2）：心愿单（价格跟踪与一键购入转记账） + 成绩/GPA（仅自己可见）
/// v1.6：末尾追加第 4 个分段「服药打卡」（tab 3），旧 0/1/2 序号不变。
class PersonalExtrasPage extends StatefulWidget {
  final AppState state;
  final int initialTab;

  /// 可选注入：默认 [PackageService.instance]，单测可传入 fake。
  final PackageService? packageService;

  /// 仅测试注入：本机 OCR 预检替身；为空时使用真实端侧 OCR。
  final VisionPreprocessService? preprocessService;
  const PersonalExtrasPage({
    super.key,
    required this.state,
    this.initialTab = 0,
    this.packageService,
    this.preprocessService,
  });

  @override
  State<PersonalExtrasPage> createState() => _PersonalExtrasPageState();
}

class _PersonalExtrasPageState extends State<PersonalExtrasPage> {
  late final VisionPreprocessService _preprocess =
      widget.preprocessService ?? VisionPreprocessService();
  bool _sendingPickup = false;
  bool _openingPickupCard = false;

  /// 普通“发到家庭群”：独立入口，只发普通群消息，不附取件码（唯一且默认不附码）。
  Future<void> _sharePackageToFamily(Map<String, dynamic> p) async {
    if (_sendingPickup) return;
    final state = widget.state;
    final scope = state.accountScopeId;
    final station = (p['pickup_station'] ?? '').toString().trim();
    final text =
        '谁方便帮我取一下快递？${station.isEmpty ? '' : ' 地点：$station'}';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('发到家庭群'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(text),
            const SizedBox(height: 8),
            const Text(
              '普通群消息，不带取件码。全体家庭成员可见。',
              style: TextStyle(fontSize: 12),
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
            child: const Text('确认发送'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    if (scope != state.accountScopeId ||
        !state.packages.any(
          (e) => e['id'] == p['id'] && e['status'] == 'pickup',
        )) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('包裹状态已变化，未发送到家庭群')),
      );
      return;
    }
    _sendingPickup = true;
    try {
      await state.postFamilyMessage(text);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('已发到家庭群')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('发送失败，请检查家庭聊天')));
      }
    } finally {
      _sendingPickup = false;
    }
  }

  /// “请家人代取”：由当前包裹查活动代取卡，有卡直达详情；无卡带入当前包裹去创建。
  /// 不再发普通群消息，也不提供“附上取件码”选项。
  Future<void> _openPickupCardForPackage(Map<String, dynamic> p) async {
    if (_openingPickupCard) return;
    final state = widget.state;
    final scope = state.accountScopeId;
    final packageId = p['id']?.toString() ?? '';
    if (packageId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('这个包裹缺少编号，无法发起代取。')),
      );
      return;
    }
    _openingPickupCard = true;
    try {
      final api = PickupCardsApi(state);
      final PickupCard? active = await api.findActiveForPackage(packageId);
      if (!mounted || scope != state.accountScopeId) return;
      if (active != null) {
        await showPickupCardDetailSheet(
          context,
          state: state,
          cardId: active.id,
          initialCard: active,
        );
        return;
      }
      final created = await showModalBottomSheet<PickupCard>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        isDismissible: false,
        enableDrag: false,
        backgroundColor: Colors.transparent,
        builder: (_) => CreatePickupSheet(
          state: state,
          initialPackage: Map<String, dynamic>.from(p),
        ),
      );
      if (!mounted || created == null) return;
      final shared = created.sharedToFamilyChat;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            shared
                ? '已创建代取卡并发到家庭群：${created.displayTitle}'
                : '代取卡已创建，但还没发到家庭群；到“家庭代取”打开这张卡可重发同一引用。',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            describePickupError(error, fallback: '加载代取卡失败，请检查网络后重试。'),
          ),
        ),
      );
    } finally {
      _openingPickupCard = false;
    }
  }

  /// GPA 目标配置（prefs `gpa_goal_v1`）。
  static const String kGpaGoalPrefsKey = 'gpa_goal_v1';

  late int _tab;
  String? _semester;

  /// 保存包裹后自动查单的本地缓存（packageId → track 响应），卡片直接外显最新物流。
  final Map<String, Map<String, dynamic>> _pkgTrackCache = {};

  // GPA 目标（保研/奖学金线）
  double _gpaTarget = 3.5;
  double _gpaTotalCredits = 160;
  String _gpaLineName = '保研线';

  PackageService get _pkgService =>
      widget.packageService ?? PackageService.instance;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab;
    _loadGpaGoal();
  }

  Future<void> _loadGpaGoal() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(kGpaGoalPrefsKey);
      if (raw == null || raw.trim().isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final target = (decoded['target_gpa'] as num?)?.toDouble();
      final credits = (decoded['total_credits'] as num?)?.toDouble();
      final line = (decoded['line'] ?? '').toString().trim();
      if (!mounted) return;
      setState(() {
        if (target != null && target > 0 && target <= 4) _gpaTarget = target;
        if (credits != null && credits > 0) _gpaTotalCredits = credits;
        if (line.isNotEmpty) _gpaLineName = line;
      });
    } catch (_) {
      // 坏配置忽略，保留默认目标。
    }
  }

  Future<void> _saveGpaGoal() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        kGpaGoalPrefsKey,
        jsonEncode(<String, dynamic>{
          'target_gpa': _gpaTarget,
          'total_credits': _gpaTotalCredits,
          'line': _gpaLineName,
        }),
      );
    } catch (_) {}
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
            _tab == 0
                ? '个人心愿单'
                : (_tab == 1
                      ? '成绩与 GPA（仅自己）'
                      : (_tab == 3 ? '服药打卡' : '快递包裹追踪')),
          ),
        ),
        floatingActionButton: _tab == 3
            ? null
            : FloatingActionButton.extended(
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
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<int>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: 10),
                    ),
                  ),
                  segments: const [
                    ButtonSegment(value: 0, label: Text('心愿单')),
                    ButtonSegment(value: 1, label: Text('成绩/GPA')),
                    ButtonSegment(value: 2, label: Text('快递包裹')),
                    ButtonSegment(value: 3, label: Text('服药打卡')),
                  ],
                  selected: {_tab},
                  onSelectionChanged: (v) => setState(() => _tab = v.first),
                ),
              ),
            ),
            Expanded(
              child: _tab == 3
                  ? MedicationPage(state: s, embedded: true)
                  : RefreshIndicator(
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
    final semesters = s.grades
        .map((g) => g['semester']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toSet();
    final selected = semesters.contains(_semester) ? _semester : null;
    final allSummary = summarizeGrades(s.grades);
    final summary = selected == null
        ? allSummary
        : summarizeGrades(s.grades, semester: selected);
    final grades = s.grades.where(
      (g) => selected == null || g['semester'] == selected,
    );
    final avgScore = summary.avgScore;
    final avgGpa = summary.avgGpa;
    final totalCredit = summary.totalCredits;
    final targetProgress = gpaTargetProgress(
      currentGpa: allSummary.avgGpa,
      earnedCredits: allSummary.totalCredits,
      totalCredits: _gpaTotalCredits,
      targetGpa: _gpaTarget,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 88),
      children: [
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final term in <String?>[null, ...semesters])
                    ChoiceChip(
                      label: Text(term ?? '全部学期'),
                      selected: term == selected,
                      onSelected: (_) => setState(() => _semester = term),
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('gpa-paste-import'),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              onPressed: _openGradePasteImport,
              icon: const Icon(Icons.content_paste_go_rounded, size: 16),
              label: const Text('粘贴导入成绩'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('gpa-goal-edit'),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
              ),
              onPressed: _openGpaGoalDialog,
              icon: const Icon(Icons.flag_outlined, size: 16),
              label: const Text('设置 GPA 目标'),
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
        const SizedBox(height: 8),
        _buildGpaGoalCard(allSummary, targetProgress),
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

  Widget _buildGpaGoalCard(GpaSummary allSummary, GpaTargetProgress progress) {
    final cs = Theme.of(context).colorScheme;
    final achieved = allSummary.hasData && progress.gap <= 0;
    final required = progress.requiredAverageGpa;
    final String detail;
    if (!allSummary.hasData) {
      detail = '录入成绩后显示目标进度（当前目标 ${_gpaTarget.toStringAsFixed(2)}）';
    } else if (achieved) {
      detail = '已达成目标 GPA（${_gpaLineName}线 ${_gpaTarget.toStringAsFixed(2)}）';
    } else if (progress.remainingCredits <= 0) {
      detail = '已修满目标总学分但未达线，差距 ${progress.gap.toStringAsFixed(2)}';
    } else if (progress.reachable && required != null) {
      detail =
          '距目标还差 ${progress.gap.toStringAsFixed(2)} · 剩余 ${progress.remainingCredits.toStringAsFixed(1)} 学分需平均绩点 ${required.toStringAsFixed(2)}';
    } else {
      detail =
          '按剩余 ${progress.remainingCredits.toStringAsFixed(1)} 学分已不可达（需平均绩点 ${required?.toStringAsFixed(2) ?? '-'}）';
    }
    return Card(
      key: const ValueKey('gpa-goal-card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'GPA 目标 · $_gpaLineName ${_gpaTarget.toStringAsFixed(2)} · 总学分 ${_gpaTotalCredits.toStringAsFixed(0)}',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                TextButton(
                  key: const ValueKey('gpa-goal-card-edit'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: _openGpaGoalDialog,
                  child: const Text('调整'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            LinearProgressIndicator(
              key: const ValueKey('gpa-goal-progress'),
              value: progress.progress,
              minHeight: 8,
              borderRadius: BorderRadius.circular(6),
              color: achieved ? Colors.green : cs.primary,
            ),
            const SizedBox(height: 6),
            Text(
              allSummary.hasData
                  ? '当前 GPA ${progress.currentGpa.toStringAsFixed(2)} · 进度 ${(progress.progress * 100).toStringAsFixed(0)}%'
                  : '暂无成绩数据',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              detail,
              key: const ValueKey('gpa-goal-detail'),
              style: TextStyle(
                fontSize: 12,
                height: 1.35,
                color: achieved ? Colors.green : cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openGpaGoalDialog() async {
    final targetCtrl = TextEditingController(
      text: _gpaTarget.toStringAsFixed(2),
    );
    final creditsCtrl = TextEditingController(
      text: _gpaTotalCredits.toStringAsFixed(0),
    );
    final lineCtrl = TextEditingController(text: _gpaLineName);
    var error = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('GPA 目标（保研 / 奖学金线）'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final preset in const <(String, double)>[
                      ('保研线', 3.7),
                      ('奖学金线', 3.5),
                      ('及格线', 2.0),
                    ])
                      ActionChip(
                        key: ValueKey('gpa-goal-preset-${preset.$2}'),
                        label: Text('${preset.$1} ${preset.$2}'),
                        onPressed: () => setS(() {
                          lineCtrl.text = preset.$1;
                          targetCtrl.text = preset.$2.toStringAsFixed(2);
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gpa-goal-target'),
                  controller: targetCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: '目标 GPA（0–4.0）'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gpa-goal-credits'),
                  controller: creditsCtrl,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: '毕业/目标总学分'),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('gpa-goal-line-name'),
                  controller: lineCtrl,
                  decoration: const InputDecoration(
                    labelText: '目标线名称（如 保研线 / 奖学金线）',
                  ),
                ),
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      error,
                      style: TextStyle(
                        color: Theme.of(ctx).colorScheme.error,
                        fontSize: 12.5,
                      ),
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
              key: const ValueKey('gpa-goal-save'),
              onPressed: () {
                final t = double.tryParse(targetCtrl.text.trim());
                final c = double.tryParse(creditsCtrl.text.trim());
                if (t == null || t <= 0 || t > 4) {
                  setS(() => error = '目标 GPA 需在 0–4.0 之间');
                  return;
                }
                if (c == null || c <= 0) {
                  setS(() => error = '总学分需大于 0');
                  return;
                }
                Navigator.pop(ctx, true);
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final t = double.tryParse(targetCtrl.text.trim()) ?? _gpaTarget;
    final c = double.tryParse(creditsCtrl.text.trim()) ?? _gpaTotalCredits;
    final line = lineCtrl.text.trim().isEmpty ? '目标线' : lineCtrl.text.trim();
    if (!mounted) return;
    setState(() {
      _gpaTarget = t;
      _gpaTotalCredits = c;
      _gpaLineName = line;
    });
    await _saveGpaGoal();
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已保存 GPA 目标')));
    }
  }

  Future<void> _openGradePasteImport() async {
    final textCtrl = TextEditingController();
    final semCtrl = TextEditingController(text: '2026秋');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          final parsed = parseGradeText(
            textCtrl.text,
            fallbackSemester: semCtrl.text.trim().isEmpty
                ? '2026秋'
                : semCtrl.text.trim(),
          );
          return AlertDialog(
            title: const Text('粘贴导入成绩'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      '每行：课程,分数,学分,学期（逗号/制表符分隔均可；表头行会自动跳过）',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('grade-import-input'),
                      controller: textCtrl,
                      minLines: 4,
                      maxLines: 8,
                      onChanged: (_) => setS(() {}),
                      decoration: const InputDecoration(
                        labelText: '成绩文本',
                        hintText: '高等数学,92,4,2026秋\n大学英语,85,2,2026秋',
                        alignLabelWithHint: true,
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('grade-import-semester'),
                      controller: semCtrl,
                      onChanged: (_) => setS(() {}),
                      decoration: const InputDecoration(
                        labelText: '默认学期（省略学期列时使用）',
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '可导入 ${parsed.rows.length} 门 · 跳过 ${parsed.skipped} 行',
                      key: const ValueKey('grade-import-preview'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: parsed.rows.isEmpty
                            ? Theme.of(ctx).colorScheme.onSurfaceVariant
                            : Theme.of(ctx).colorScheme.primary,
                      ),
                    ),
                    for (final e in parsed.errors.take(5))
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text(
                          '· $e',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Theme.of(ctx).colorScheme.error,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('grade-import-confirm'),
                onPressed: parsed.rows.isEmpty
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: const Text('导入'),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true) return;
    final parsed = parseGradeText(
      textCtrl.text,
      fallbackSemester: semCtrl.text.trim().isEmpty
          ? '2026秋'
          : semCtrl.text.trim(),
    );
    var imported = 0;
    var failed = 0;
    for (final row in parsed.rows) {
      try {
        await widget.state.addGrade(
          courseName: row.courseName,
          score: row.score,
          credit: row.credit,
          semester: row.semester,
        );
        imported++;
      } catch (_) {
        failed++;
      }
    }
    final skipped = parsed.skipped + failed;
    final msg = imported == 0
        ? '未导入任何课程${skipped > 0 ? '（跳过 $skipped 行）' : '，请检查格式'}'
        : '已导入 $imported 门课程${skipped > 0 ? '，跳过 $skipped 行' : ''}';
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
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
                      fillTextIfPresent(curCtrl, pickField(f, 'current_price'));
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
    final cs = Theme.of(context).colorScheme;
    if (s.packages.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.5),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.local_shipping_outlined,
                  size: 36,
                  color: cs.primary,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                '暂无快递包裹',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                '添加单号与收件人手机尾号即可自动识别快递并查询实时轨迹',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _addPackageDialog,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('添加快递单号'),
              ),
            ],
          ),
        ),
      );
    }
    const statusMap = {
      'in_transit': ('运输中', Color(0xFF2563EB), Icons.local_shipping_outlined),
      'pickup': ('待取件', Color(0xFFD97706), Icons.inventory_2_outlined),
      'delivered': ('已签收', Color(0xFF16A34A), Icons.check_circle_outline),
    };
    final inTransitCount = s.packages
        .where((p) => (p['status'] ?? 'in_transit').toString() == 'in_transit')
        .length;
    final pickupCount = s.packages
        .where((p) => (p['status'] ?? '').toString() == 'pickup')
        .length;
    final deliveredCount = s.packages
        .where((p) => (p['status'] ?? '').toString() == 'delivered')
        .length;

    final sorted = [
      ...s.packages.where((p) => p['status'] == 'pickup'),
      ...s.packages.where((p) => p['status'] != 'pickup'),
    ];
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 92),
      itemCount: s.packages.length + 1,
      itemBuilder: (_, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                _pkgStatPill('在途', inTransitCount, const Color(0xFF2563EB)),
                const SizedBox(width: 8),
                _pkgStatPill('待取件', pickupCount, const Color(0xFFD97706)),
                const SizedBox(width: 8),
                _pkgStatPill('已签收', deliveredCount, const Color(0xFF16A34A)),
              ],
            ),
          );
        }
        final p = sorted[index - 1];
        final id = p['id']?.toString() ?? '';
        final st = (p['status'] ?? 'in_transit').toString();
        final meta =
            statusMap[st] ??
            ('运输中', const Color(0xFF2563EB), Icons.local_shipping_outlined);
        final no = (p['tracking_no'] ?? '').toString().trim();
        final cached = _pkgTrackCache[id];
        final carrierText = ((cached?['carrier'] ?? p['carrier']) ?? '')
            .toString()
            .trim();
        final latestInfo = ((cached?['latest_info'] ?? p['latest_info']) ?? '')
            .toString()
            .trim();
        final cachedSource = (cached?['source'] ?? '').toString().trim();
        final notes = (p['notes'] ?? '').toString().trim();
        final pickupCode = (p['pickup_code'] ?? '').toString().trim();
        final pickupStation = (p['pickup_station'] ?? '').toString().trim();
        final phoneTail = (p['phone_tail'] ?? '').toString().trim();
        final title = (p['title'] ?? '').toString().trim();

        return Card(
          margin: const EdgeInsets.only(bottom: 10),
          elevation: 0,
          color: cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.5)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _trackAndShowDetail(p),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: meta.$2.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(meta.$3, color: meta.$2, size: 21),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title.isNotEmpty
                                  ? title
                                  : (carrierText.isNotEmpty
                                        ? '$carrierText包裹'
                                        : '快递包裹'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (carrierText.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                carrierText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () {
                          final next = st == 'in_transit'
                              ? 'pickup'
                              : (st == 'pickup' ? 'delivered' : 'in_transit');
                          s.updatePackageStatus(p, next);
                        },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: meta.$2.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            meta.$1,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: meta.$2,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: no.isEmpty
                            ? null
                            : () {
                                Clipboard.setData(ClipboardData(text: no));
                                ScaffoldMessenger.of(context)
                                  ..hideCurrentSnackBar()
                                  ..showSnackBar(
                                    SnackBar(content: Text('已复制单号：$no')),
                                  );
                              },
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest.withValues(
                              alpha: 0.65,
                            ),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '单号 $no',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: cs.onSurface,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                Icons.copy_rounded,
                                size: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ],
                          ),
                        ),
                      ),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => _editPackagePhoneAndTrack(p),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: phoneTail.isNotEmpty
                                ? cs.primaryContainer.withValues(alpha: 0.55)
                                : const Color(0xFFD97706)
                                      .withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.phone_android_rounded,
                                size: 13,
                                color: phoneTail.isNotEmpty
                                    ? cs.primary
                                    : const Color(0xFFD97706),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                phoneTail.isNotEmpty
                                    ? '手机尾号 $phoneTail'
                                    : '补手机尾号查单',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: phoneTail.isNotEmpty
                                      ? cs.primary
                                      : const Color(0xFFD97706),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (pickupCode.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: ActionChip(
                        key: ValueKey('package-pickup-copy-$id'),
                        avatar: const Icon(Icons.content_copy, size: 15),
                        label: Text(
                          '取件码 $pickupCode${pickupStation.isNotEmpty ? ' · $pickupStation' : ''}',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                        backgroundColor: Colors.orange.withValues(alpha: 0.18),
                        visualDensity: VisualDensity.compact,
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: pickupCode),
                          );
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('已复制取件码')),
                          );
                        },
                      ),
                    ),
                  if (st == 'pickup' && s.isConfigured)
                    Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        TextButton.icon(
                          key: ValueKey('package-pickup-card-$id'),
                          icon: const Icon(Icons.family_restroom),
                          label: const Text('请家人代取'),
                          onPressed: _openingPickupCard
                              ? null
                              : () => _openPickupCardForPackage(p),
                        ),
                        TextButton.icon(
                          key: ValueKey('package-share-family-$id'),
                          icon: const Icon(Icons.send_outlined),
                          label: const Text('发到家庭群'),
                          onPressed: _sendingPickup
                              ? null
                              : () => _sharePackageToFamily(p),
                        ),
                      ],
                    ),
                  if (latestInfo.isNotEmpty || notes.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surface.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: cs.outlineVariant.withValues(alpha: 0.35),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                Icons.timeline_rounded,
                                size: 14,
                                color: meta.$2,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                latestInfo.isNotEmpty ? '最新物流' : '包裹备注',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              if (cachedSource.isNotEmpty) ...[
                                const Spacer(),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cachedSource == 'alicloud'
                                        ? cs.primaryContainer
                                        : cs.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    cachedSource == 'alicloud'
                                        ? '官方物流'
                                        : '网页兜底',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: cachedSource == 'alicloud'
                                          ? cs.onPrimaryContainer
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            latestInfo.isNotEmpty ? latestInfo : notes,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              height: 1.4,
                              color: cs.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                        ),
                        onPressed: () => _trackAndShowDetail(p),
                        icon: const Icon(Icons.search_rounded, size: 16),
                        label: const Text(
                          '查物流',
                          style: TextStyle(fontSize: 12.5),
                        ),
                      ),
                      const SizedBox(width: 6),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        onPressed: () => _editPackagePhoneAndTrack(p),
                        icon: const Icon(
                          Icons.phone_android_outlined,
                          size: 16,
                        ),
                        label: Text(
                          phoneTail.isEmpty ? '填手机号' : '改手机号',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        tooltip: '删除包裹',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.delete_outline_rounded,
                          size: 20,
                          color: cs.onSurfaceVariant,
                        ),
                        onPressed: () =>
                            s.deleteItem('packages', p['id'].toString()),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _pkgStatPill(String label, int count, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.09),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              '$count',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: color.withValues(alpha: 0.9),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editPackagePhoneAndTrack(Map<String, dynamic> pkg) async {
    final ctrl = TextEditingController(
      text: (pkg['phone_tail'] ?? '').toString().trim(),
    );
    final phone = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('收件人手机号 / 尾号'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          maxLength: 11,
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(11),
          ],
          decoration: const InputDecoration(
            labelText: '手机尾号或完整手机号',
            hintText: '4 位尾号或 11 位手机号（如 1234）',
            counterText: '',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('保存并重查'),
          ),
        ],
      ),
    );
    if (phone == null || phone.isEmpty || !mounted) return;
    if (phone.length < 4) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请至少输入 4 位手机尾号')));
      return;
    }
    await widget.state.updatePackagePhoneTail(pkg, phone);
    if (!mounted) return;
    final updatedPkg = <String, dynamic>{
      ...pkg,
      'phone_tail': phone.length > 4
          ? phone.substring(phone.length - 4)
          : phone,
    };
    await _trackAndShowDetail(updatedPkg, mobileOverride: phone);
  }

  Future<void> _trackAndShowDetail(
    Map<String, dynamic> pkg, {
    String? mobileOverride,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      const SnackBar(
        content: Text('正在主动识别快递并抓取最新物流…'),
        duration: Duration(seconds: 2),
      ),
    );
    try {
      final res = await widget.state.refreshPackageTracking(
        pkg,
        packageService: _pkgService,
        mobileOverride: mobileOverride,
      );
      if (!mounted) return;
      final pkgId = pkg['id']?.toString();
      if (pkgId != null && pkgId.isNotEmpty) {
        setState(() => _pkgTrackCache[pkgId] = Map<String, dynamic>.from(res));
      }
      final traces = (res['traces'] as List<dynamic>? ?? [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final queryUrl = (res['query_url'] ?? '').toString();
      final no = (pkg['tracking_no'] ?? '').toString();
      final statusDesc = (res['logistics_status_desc'] ?? '').toString().trim();
      final courier = (res['courier'] ?? '').toString().trim();
      final courierPhone = (res['courier_phone'] ?? '').toString().trim();
      final source = (res['source'] ?? '').toString().trim();
      final adminAlert = (res['admin_alert'] ?? '').toString().trim();
      final phoneTail = (pkg['phone_tail'] ?? '').toString().trim();

      await showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          final carrierLabel = (res['carrier'] ?? pkg['carrier'] ?? '')
              .toString()
              .trim();
          final showFallbackAdminHint =
              widget.state.isAdmin &&
              source == 'kuaidi100' &&
              adminAlert.isEmpty;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.82,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(
                          color: cs.outlineVariant.withValues(alpha: 0.45),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  carrierLabel.isNotEmpty
                                      ? carrierLabel
                                      : (pkg['title'] ?? '快递详情').toString(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(ctx).textTheme.titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w800),
                                ),
                              ),
                              if (statusDesc.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: cs.primaryContainer,
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    statusDesc,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: cs.onPrimaryContainer,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '单号：$no',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                              if (phoneTail.isNotEmpty)
                                Text(
                                  '手机尾号：$phoneTail',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              if (source.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: source == 'alicloud'
                                        ? cs.primaryContainer
                                        : cs.surfaceContainerHighest,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    source == 'alicloud' ? '官方物流' : '网页兜底',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: source == 'alicloud'
                                          ? cs.onPrimaryContainer
                                          : cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (courier.isNotEmpty || courierPhone.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: courierPhone.isEmpty
                            ? null
                            : () {
                                Clipboard.setData(
                                  ClipboardData(text: courierPhone),
                                );
                                messenger.showSnackBar(
                                  SnackBar(
                                    content: Text('已复制派件员电话：$courierPhone'),
                                  ),
                                );
                              },
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: cs.primaryContainer.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                Icons.delivery_dining_outlined,
                                size: 18,
                                color: cs.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '派件员：${courier.isNotEmpty ? courier : '—'}${courierPhone.isNotEmpty ? ' · $courierPhone' : ''}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: cs.onPrimaryContainer,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (courierPhone.isNotEmpty)
                                Text(
                                  '复制电话',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: cs.primary,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ],
                    if (adminAlert.isNotEmpty || showFallbackAdminHint) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: adminAlert.isNotEmpty
                              ? cs.errorContainer
                              : const Color(0xFFD97706).withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              size: 18,
                              color: adminAlert.isNotEmpty
                                  ? cs.onErrorContainer
                                  : const Color(0xFFB45309),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                adminAlert.isNotEmpty ? '管理员提醒：$adminAlert' : '管理员提醒：当前使用网页兜底，请确认服务端容器已注入 EXPRESS_API_APPCODE 并重启',
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.4,
                                  color: adminAlert.isNotEmpty
                                      ? cs.onErrorContainer
                                      : const Color(0xFFB45309),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    if (traces.isEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest.withValues(
                            alpha: 0.4,
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          (res['latest_info'] ?? '暂无物流轨迹').toString(),
                          style: TextStyle(
                            fontSize: 13.5,
                            height: 1.5,
                            color: cs.onSurface,
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: traces.length,
                          itemBuilder: (_, idx) {
                            final t = traces[idx];
                            final isFirst = idx == 0;
                            final isLast = idx == traces.length - 1;
                            final timeText = (t['time'] ?? '')
                                .toString()
                                .trim();
                            final ctxText = (t['context'] ?? '')
                                .toString()
                                .trim();
                            return IntrinsicHeight(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: 22,
                                    child: Column(
                                      children: [
                                        const SizedBox(height: 5),
                                        Container(
                                          width: isFirst ? 10 : 8,
                                          height: isFirst ? 10 : 8,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: isFirst
                                                ? cs.primary
                                                : cs.outlineVariant,
                                          ),
                                        ),
                                        if (!isLast)
                                          Expanded(
                                            child: Container(
                                              width: 1.5,
                                              margin:
                                                  const EdgeInsets.symmetric(
                                                    vertical: 3,
                                                  ),
                                              color: cs.outlineVariant
                                                  .withValues(alpha: 0.55),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Padding(
                                      padding: const EdgeInsets.only(
                                        bottom: 12,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (timeText.isNotEmpty)
                                            Text(
                                              timeText,
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: isFirst
                                                    ? FontWeight.w700
                                                    : FontWeight.w500,
                                                color: isFirst
                                                    ? cs.primary
                                                    : cs.onSurfaceVariant,
                                              ),
                                            ),
                                          if (ctxText.isNotEmpty)
                                            Padding(
                                              padding: const EdgeInsets.only(
                                                top: 2,
                                              ),
                                              child: Text(
                                                ctxText,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  height: 1.4,
                                                  fontWeight: isFirst
                                                      ? FontWeight.w600
                                                      : FontWeight.w400,
                                                  color: isFirst
                                                      ? cs.onSurface
                                                      : cs.onSurfaceVariant,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _trackAndShowDetail(
                              pkg,
                              mobileOverride: mobileOverride,
                            );
                          },
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: const Text('重新查询'),
                        ),
                        OutlinedButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _editPackagePhoneAndTrack(pkg);
                          },
                          icon: const Icon(Icons.phone_android, size: 16),
                          label: Text(phoneTail.isEmpty ? '填手机号重查' : '改手机号重查'),
                        ),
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
                        if (queryUrl.isNotEmpty)
                          TextButton.icon(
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
                            label: const Text('外部网页'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
    } catch (e) {
      if (mounted) {
        messenger.showSnackBar(SnackBar(content: Text('查单失败：$e')));
      }
    }
  }

  Future<void> _addPackageDialog() async {
    final titleCtrl = TextEditingController();
    final noCtrl = TextEditingController();
    final phoneTailCtrl = TextEditingController();
    final pickupCodeCtrl = TextEditingController();
    final pickupStationCtrl = TextEditingController();
    final notesCtrl = TextEditingController();
    final aiWarnings = <String>[];
    var carrier = '';
    String? detectedHint;
    String? inlineError;
    var ocrBusy = false;

    // 记住本人手机尾号，下次自动预填。
    try {
      final prefs = await SharedPreferences.getInstance();
      phoneTailCtrl.text = prefs.getString('package_phone_tail') ?? '';
    } catch (_) {}
    if (!mounted) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) {
          void applyTrackingNo(String raw) {
            final cleaned = raw.trim().replaceAll(RegExp(r'\s+'), '');
            noCtrl.text = cleaned;
            final detected = detectCarrierByTrackingNo(cleaned);
            if (detected != null) {
              carrier = detected;
              detectedHint = '已识别快递公司：$detected';
            } else {
              detectedHint = null;
            }
          }

          Future<void> pasteFromClipboard() async {
            String text = '';
            try {
              final data = await Clipboard.getData(Clipboard.kTextPlain);
              text = data?.text?.trim() ?? '';
            } catch (_) {}
            if (!ctx.mounted) return;
            if (text.isEmpty) {
              setS(() => inlineError = '剪贴板里没有文字内容');
              return;
            }
            final info = parsePickupSms(text);
            final compact = text.replaceAll(RegExp(r'\s+'), '');
            final plainTracking =
                looksLikeTrackingNo(compact) && !info.hasPickup;
            setS(() {
              inlineError = null;
              if (plainTracking) {
                applyTrackingNo(compact);
                return;
              }
              if (info.trackingNo != null) {
                applyTrackingNo(info.trackingNo!);
              }
              final c = info.carrier ?? detectCarrierByTrackingNo(noCtrl.text);
              if (c != null) {
                carrier = c;
                detectedHint = '已识别快递公司：$c';
              }
              if (info.pickupCode != null) {
                pickupCodeCtrl.text = info.pickupCode!;
              }
              if (info.pickupStation != null) {
                pickupStationCtrl.text = info.pickupStation!;
              }
              if (!info.hasAny) {
                inlineError = '未识别到单号或取件码，请手动填写';
              }
            });
          }

          Future<void> scanTrackingNo() async {
            final code = await showDialog<String>(
              context: ctx,
              builder: (_) => const _InlineScanDialog(),
            );
            if (code == null || code.trim().isEmpty || !ctx.mounted) return;
            setS(() {
              applyTrackingNo(code);
              inlineError = null;
            });
          }

          Future<void> recognizeLabel() async {
            if (ocrBusy) return;
            if (!widget.state.isConfigured) {
              setS(() => inlineError = '尚未连接服务器，无法识图面单，请手动填写或扫码');
              return;
            }
            final source = await showModalBottomSheet<ImageSource>(
              context: ctx,
              builder: (sheetCtx) => SafeArea(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ListTile(
                      leading: const Icon(Icons.photo_library_outlined),
                      title: const Text('从相册选择（推荐截图）'),
                      onTap: () => Navigator.pop(sheetCtx, ImageSource.gallery),
                    ),
                    ListTile(
                      leading: const Icon(Icons.photo_camera_outlined),
                      title: const Text('拍照识别面单'),
                      onTap: () => Navigator.pop(sheetCtx, ImageSource.camera),
                    ),
                  ],
                ),
              ),
            );
            if (source == null || !ctx.mounted) return;
            setS(() {
              ocrBusy = true;
              inlineError = null;
            });
            try {
              final picker = ImagePicker();
              final XFile? file;
              try {
                file = await picker.pickImage(
                  source: source,
                  maxWidth: 1600,
                  maxHeight: 1600,
                  imageQuality: 80,
                );
              } catch (_) {
                if (ctx.mounted) {
                  setS(() {
                    ocrBusy = false;
                    inlineError = source == ImageSource.camera
                        ? '无法打开相机，请检查权限后手动填写'
                        : '无法打开相册，请检查权限后重试';
                  });
                }
                return;
              }
              if (file == null) {
                if (ctx.mounted) setS(() => ocrBusy = false);
                return;
              }
              final bytes = await file.readAsBytes();
              if (bytes.isEmpty) {
                if (ctx.mounted) {
                  setS(() {
                    ocrBusy = false;
                    inlineError = '未读取到图片内容，请换一张图片重试';
                  });
                }
                return;
              }
              if (bytes.length > kRecognizeMaxImageBytes) {
                if (ctx.mounted) {
                  setS(() {
                    ocrBusy = false;
                    inlineError = '图片超过 2MB，请裁剪或换一张更清晰的图片后重试';
                  });
                }
                return;
              }
              // 先在本机 OCR 判定内容；失败/无法判定/命中敏感内容都不上传云端。
              final precheck = await precheckClientImageForCloud(
                _preprocess,
                bytes,
                kind: 'package',
                name: file.name,
                mimeType: mimeForImagePath(file.path),
                filePath: file.path,
              );
              if (!ctx.mounted) return;
              if (!precheck.allowed) {
                setS(() {
                  ocrBusy = false;
                  inlineError =
                      '${precheck.reason ?? '图片未通过本机安全预检，不会上传云端模型。'}也可手动填写或扫码。';
                });
                return;
              }
              final upload = precheck.preprocess!;
              final res = await widget.state.client.recognizeFormImage(
                'package',
                base64Encode(upload.bytes),
                mime: upload.mimeType,
              );
              final outcome = RecognizeOutcome.fromResponse(res);
              final f = outcome.fields;
              final trackingNo = pickField(f, 'tracking_no');
              final recognizedCarrier = pickField(f, 'carrier');
              final pickupCode = pickField(f, 'pickup_code');
              if (!ctx.mounted) return;
              setS(() {
                ocrBusy = false;
                fillTextIfPresent(titleCtrl, pickField(f, 'title'));
                if (trackingNo.isNotEmpty) {
                  applyTrackingNo(trackingNo);
                } else {
                  fillTextIfPresent(noCtrl, trackingNo);
                }
                fillTextIfPresent(pickupCodeCtrl, pickupCode);
                if (recognizedCarrier.isNotEmpty) {
                  carrier = recognizedCarrier;
                  detectedHint = '已识别快递公司：$recognizedCarrier';
                }
                aiWarnings
                  ..clear()
                  ..addAll(outcome.warnings);
                if (trackingNo.isEmpty && pickupCode.isEmpty) {
                  inlineError = '未识别到单号或取件码，请核对图片后手动填写';
                }
              });
            } on ApiException catch (e) {
              if (ctx.mounted) {
                setS(() {
                  ocrBusy = false;
                  final msg = e.message.trim();
                  inlineError = '识别失败：${msg.isEmpty ? '请稍后重试或手动填写' : msg}';
                });
              }
            } catch (_) {
              if (ctx.mounted) {
                setS(() {
                  ocrBusy = false;
                  inlineError = '识别失败，请稍后重试或手动填写';
                });
              }
            }
          }

          Widget smallIcon(
            Key key,
            String tooltip,
            IconData icon,
            VoidCallback? onPressed,
          ) => IconButton(
            key: key,
            tooltip: tooltip,
            icon: Icon(icon, size: 20),
            onPressed: onPressed,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          );

          return AlertDialog(
            title: const Text('记录快递包裹（单号驱动）'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    key: const ValueKey('package-tracking-input'),
                    controller: noCtrl,
                    decoration: const InputDecoration(
                      labelText: '快递单号',
                      hintText: '保存后自动查物流',
                      isDense: true,
                    ),
                    onChanged: (v) {
                      final detected = detectCarrierByTrackingNo(v);
                      setS(() {
                        if (detected != null) {
                          carrier = detected;
                          detectedHint = '已识别快递公司：$detected';
                        } else {
                          detectedHint = null;
                        }
                        inlineError = null;
                      });
                    },
                  ),
                  const SizedBox(height: 4),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      smallIcon(
                        const ValueKey('package-paste-clipboard'),
                        '粘贴剪贴板',
                        Icons.content_paste_go,
                        pasteFromClipboard,
                      ),
                      smallIcon(
                        const ValueKey('package-scan-btn'),
                        '相机扫码',
                        Icons.qr_code_scanner,
                        scanTrackingNo,
                      ),
                      smallIcon(
                        const ValueKey('package-ocr-btn'),
                        '识图面单',
                        Icons.photo_camera_outlined,
                        ocrBusy ? null : recognizeLabel,
                      ),
                    ],
                  ),
                  if (detectedHint != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        detectedHint!,
                        key: const ValueKey('package-carrier-hint'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Theme.of(ctx).colorScheme.primary,
                        ),
                      ),
                    ),
                  const SizedBox(height: 8),
                  AppDropdownField<String>(
                    key: const ValueKey('package-carrier-dropdown'),
                    label: '快递公司',
                    hint: '留空自动识别',
                    value: carrier.trim().isEmpty ? null : carrier,
                    items: [
                      for (final c in kPackageCarriers)
                        AppDropdownOption<String>(value: c, label: c),
                    ],
                    allowCustom: true,
                    customLabel: '自定义快递公司…',
                    customDialogTitle: '输入快递公司',
                    onChanged: (v) => setS(() {
                      carrier = v ?? '';
                      detectedHint = null;
                    }),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: titleCtrl,
                    decoration: const InputDecoration(
                      labelText: '物品名称',
                      hintText: '留空自动命名',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('package-phone-tail'),
                    controller: phoneTailCtrl,
                    keyboardType: TextInputType.number,
                    maxLength: 11,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(11),
                    ],
                    decoration: const InputDecoration(
                      labelText: '收件人手机号 / 尾号',
                      hintText: '4 位尾号或 11 位手机号（顺丰/中通/京东查单常需）',
                      counterText: '',
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('package-pickup-code'),
                          controller: pickupCodeCtrl,
                          decoration: const InputDecoration(
                            labelText: '取件码',
                            hintText: '如 8-2-1024',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('package-pickup-station'),
                          controller: pickupStationCtrl,
                          decoration: const InputDecoration(
                            labelText: '驿站/快递柜位置',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: notesCtrl,
                    decoration: const InputDecoration(labelText: '备注（选填）'),
                  ),
                  if (aiWarnings.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final w in aiWarnings)
                            Text(
                              '· $w',
                              style: TextStyle(
                                fontSize: 12,
                                color: Colors.orange.shade800,
                              ),
                            ),
                        ],
                      ),
                    ),
                  if (inlineError != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        inlineError!,
                        key: const ValueKey('package-dialog-error'),
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Theme.of(ctx).colorScheme.error,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('package-cancel'),
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('package-save'),
                onPressed: () {
                  final rawNo = noCtrl.text.trim();
                  if (rawNo.isEmpty) {
                    setS(() => inlineError = '请填写快递单号');
                    return;
                  }
                  final tail = phoneTailCtrl.text.trim();
                  if (tail.isNotEmpty &&
                      !RegExp(r'^\d{4,11}$').hasMatch(tail)) {
                    setS(() => inlineError = '请输入 4 位手机尾号或 11 位完整手机号');
                    return;
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('保存'),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true) return;
    final no = noCtrl.text.trim().replaceAll(RegExp(r'\s+'), '');
    if (no.isEmpty) return;
    final carrierFinal = carrier.trim();
    final tail = phoneTailCtrl.text.trim();
    var title = titleCtrl.text.trim();
    if (title.isEmpty) {
      title = '${carrierFinal.isEmpty ? '快递' : carrierFinal}包裹';
    }
    final pickupCode = pickupCodeCtrl.text.trim();
    final pickupStation = pickupStationCtrl.text.trim();
    final notes = notesCtrl.text.trim();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (RegExp(r'^\d{4,11}$').hasMatch(tail)) {
        await prefs.setString('package_phone_tail', tail);
      }
    } catch (_) {}

    final tracked = await widget.state.addPackage(
      title: title,
      carrier: carrierFinal,
      trackingNo: no,
      notes: notes,
      phoneTail: tail,
      pickupCode: pickupCode,
      pickupStation: pickupStation,
      packageService: _pkgService,
    );
    if (tracked != null && mounted) {
      Map<String, dynamic>? created;
      for (final p in widget.state.packages) {
        if ((p['tracking_no'] ?? '').toString() == no) {
          created = p;
          break;
        }
      }
      final key = created?['id']?.toString();
      if (key != null && key.isNotEmpty) {
        setState(
          () => _pkgTrackCache[key] = Map<String, dynamic>.from(tracked),
        );
      }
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
                  decoration: const InputDecoration(labelText: '百分制成绩（如 92）'),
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
                  decoration: const InputDecoration(labelText: '学期（如 2026秋）'),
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
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
        return;
      }
      // 识别明细全部无效：退回用当前输入框内容按原逻辑保存
    }

    final sc = double.tryParse(scoreCtrl.text.trim());
    final cr = double.tryParse(creditCtrl.text.trim());
    if (nameCtrl.text.trim().isNotEmpty && sc != null && cr != null) {
      await widget.state.addGrade(
        courseName: nameCtrl.text,
        score: sc,
        credit: cr,
        semester: semCtrl.text,
      );
    }
  }
}

/// 轻量内嵌扫码弹窗：对准快递面单条码，识别到第一枚条码即返回。
class _InlineScanDialog extends StatefulWidget {
  const _InlineScanDialog();

  @override
  State<_InlineScanDialog> createState() => _InlineScanDialogState();
}

class _InlineScanDialogState extends State<_InlineScanDialog> {
  bool _handled = false;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 280,
        height: 380,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Row(
                children: [
                  const Icon(Icons.qr_code_scanner, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '扫描快递单号',
                      style: Theme.of(context).textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: MobileScanner(
                onDetect: (capture) {
                  if (_handled) return;
                  final barcodes = capture.barcodes;
                  if (barcodes.isEmpty) return;
                  final code = barcodes.first.rawValue?.trim() ?? '';
                  if (code.isEmpty) return;
                  _handled = true;
                  Navigator.of(context).pop(code);
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
