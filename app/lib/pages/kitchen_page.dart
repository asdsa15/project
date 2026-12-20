import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../services/api_client.dart';
import '../services/app_state.dart';
import '../utils/kitchen.dart';
import '../utils/recognize_fields.dart';
import '../widgets/recognize_fill_button.dart' show kRecognizeMaxImageBytes;

/// 厨房识图选图实现；默认用 ImagePicker 压缩选图（测试可注入替身）。
typedef KitchenImagePicker = Future<XFile?> Function(ImageSource source);

/// 厨房识图请求实现；默认走 `state.client.recognizeFormImage`（测试可注入替身）。
typedef KitchenRecognizer =
    Future<Map<String, dynamic>> Function(
      String kind,
      String base64Data,
      String mime,
    );

/// 把异常转成给用户看的短文案。
String kitchenErrorText(Object e) {
  if (e is ApiException) {
    final m = e.message.trim();
    return m.isEmpty ? 'HTTP ${e.statusCode}' : m;
  }
  final s = e.toString();
  return s.startsWith('Exception: ') ? s.substring('Exception: '.length) : s;
}

bool _notDeleted(Map<String, dynamic> m) {
  final d = m['deleted_at'];
  return d == null || d.toString().trim().isEmpty;
}

int _intOf(dynamic v) {
  if (v is num) return v.toInt();
  if (v is bool) return v ? 1 : 0;
  return int.tryParse((v ?? '').toString()) ?? 0;
}

Map<String, dynamic>? _findById(
  List<Map<String, dynamic>> list,
  String? id,
) {
  if (id == null || id.isEmpty) return null;
  for (final e in list) {
    if (e['id']?.toString() == id) return e;
  }
  return null;
}

/// 步骤按行拆分为非空行（保留用户原文）。
List<String> _recipeSteps(Map<String, dynamic> recipe) {
  final raw = (recipe['steps'] ?? '').toString();
  return raw
      .split('\n')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
}

/// 展示用的步骤文本：去掉用户可能已经写上的序号前缀，避免出现「1. 1. …」。
String _displayStep(String line) {
  return line.replaceFirst(RegExp(r'^\s*\d+\s*[\.、\)．）]\s*'), '').trim();
}

Widget _emptyBox(
  ColorScheme cs,
  IconData icon,
  String title,
  String subtitle,
) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 16),
    child: Column(
      children: [
        Icon(icon, size: 56, color: cs.primary.withValues(alpha: 0.45)),
        const SizedBox(height: 12),
        Text(
          title,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w700,
            color: cs.onSurface,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          subtitle,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 12.5,
            height: 1.4,
            color: cs.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );
}

/// 家庭厨房：库存 / 菜谱 / 餐单 三个页签。
class KitchenPage extends StatefulWidget {
  const KitchenPage({
    super.key,
    required this.state,
    this.picker,
    this.recognizer,
  });

  final AppState state;

  /// 仅测试注入：选图替身；为空时使用 ImagePicker。
  final KitchenImagePicker? picker;

  /// 仅测试注入：识图请求替身；为空时调用 `state.client.recognizeFormImage`。
  final KitchenRecognizer? recognizer;

  @override
  State<KitchenPage> createState() => _KitchenPageState();
}

class _KitchenPageState extends State<KitchenPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tab;
  final ImagePicker _imagePicker = ImagePicker();
  late final DateTime _today;
  late DateTime _selectedDay;
  bool _recognizing = false;

  AppState get _state => widget.state;

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 3, vsync: this);
    _today = dateOnly(DateTime.now());
    _selectedDay = _today;
    _tab.addListener(_onTabChanged);
  }

  void _onTabChanged() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void dispose() {
    _tab.removeListener(_onTabChanged);
    _tab.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 通用
  // ---------------------------------------------------------------------------

  void _snack(String msg) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _refresh() async {
    try {
      await _state.syncAll();
      if (!mounted) return;
      final err = _state.lastError;
      if (err != null && err.trim().isNotEmpty) _snack('刷新失败：$err');
    } catch (e) {
      _snack('刷新失败：${kitchenErrorText(e)}');
    }
  }

  Future<bool> _runAction(
    Future<void> Function() action, {
    required String okMessage,
    required String failPrefix,
  }) async {
    try {
      await action();
      if (!mounted) return false;
      _snack(okMessage);
      return true;
    } catch (e) {
      if (!mounted) return false;
      _snack('$failPrefix：${kitchenErrorText(e)}');
      return false;
    }
  }

  Future<bool> _confirmDelete({
    required String title,
    required String content,
    required String confirmLabel,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('confirm-delete-ok'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return ok == true;
  }

  // ---------------------------------------------------------------------------
  // 页面骨架
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('家庭厨房'),
        actions: [
          IconButton(
            key: const ValueKey('kitchen-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _state.isSyncing ? null : _refresh,
          ),
        ],
        bottom: TabBar(
          controller: _tab,
          tabs: const [
            Tab(key: ValueKey('kitchen-tab-pantry'), text: '库存'),
            Tab(key: ValueKey('kitchen-tab-recipes'), text: '菜谱'),
            Tab(key: ValueKey('kitchen-tab-meals'), text: '餐单'),
          ],
        ),
      ),
      body: AnimatedBuilder(
        animation: _state,
        builder: (context, _) => TabBarView(
          controller: _tab,
          children: [
            _buildPantryTab(context),
            _buildRecipesTab(context),
            _buildMealsTab(context),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 库存
  // ---------------------------------------------------------------------------

  Widget _buildPantryTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final items = _state.pantryItems.where(_notDeleted).toList();
    final expired = <Map<String, dynamic>>[];
    final soon = <Map<String, dynamic>>[];
    final other = <Map<String, dynamic>>[];
    for (final m in items) {
      final st = pantryStatus(m['expiry_date']?.toString(), now: _today);
      if (st == 'expired') {
        expired.add(m);
      } else if (st == 'soon') {
        soon.add(m);
      } else {
        other.add(m);
      }
    }
    int byExpiry(Map<String, dynamic> a, Map<String, dynamic> b) {
      final da = parseDateText(a['expiry_date']?.toString());
      final db = parseDateText(b['expiry_date']?.toString());
      if (da == null && db == null) return 0;
      if (da == null) return 1;
      if (db == null) return -1;
      return da.compareTo(db);
    }

    expired.sort(byExpiry);
    soon.sort(byExpiry);
    other.sort(byExpiry);

    final empty = items.isEmpty;
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: const ValueKey('kitchen-pantry-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: [
          Row(
            children: [
              Expanded(
                flex: 5,
                child: FilledButton.icon(
                  key: const ValueKey('pantry-add'),
                  onPressed: () => _openPantryForm(),
                  icon: const Icon(Icons.add, size: 18),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  label: Text(empty ? '添加第一件食材' : '添加'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 4,
                child: OutlinedButton.icon(
                  key: const ValueKey('pantry-recognize'),
                  onPressed: _recognizing ? null : _recognizePantry,
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  icon: _recognizing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.document_scanner_outlined, size: 18),
                  label: Text(_recognizing ? '识别中…' : '识图入库'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (empty)
            _emptyBox(
              cs,
              Icons.kitchen_outlined,
              '冰箱还是空的',
              '记下家里的食材，临期时及时提醒自己，不让好东西被遗忘。',
            )
          else ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Icon(Icons.inventory_2_outlined, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '共 ${items.length} 件 · 临期 ${soon.length} 件 · 已过期 ${expired.length} 件',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSecondaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            ..._pantryGroup(context, '已过期', expired),
            ..._pantryGroup(context, '3 天内到期', soon),
            ..._pantryGroup(context, '其他', other),
          ],
        ],
      ),
    );
  }

  List<Widget> _pantryGroup(
    BuildContext context,
    String title,
    List<Map<String, dynamic>> rows,
  ) {
    if (rows.isEmpty) return const [];
    final cs = Theme.of(context).colorScheme;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 12, 4, 6),
        child: Row(
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '${rows.length}',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      for (final m in rows) _pantryCard(context, m),
    ];
  }

  Widget _pantryCard(BuildContext context, Map<String, dynamic> m) {
    final cs = Theme.of(context).colorScheme;
    final id = m['id']?.toString() ?? '';
    final expiry = m['expiry_date']?.toString();
    final status = pantryStatus(expiry, now: _today);
    final label = pantryStatusLabel(expiry, now: _today);
    Color badgeColor;
    switch (status) {
      case 'expired':
        badgeColor = cs.error;
        break;
      case 'soon':
        badgeColor = Colors.orange.shade800;
        break;
      case 'ok':
        badgeColor = Colors.green.shade700;
        break;
      default:
        badgeColor = cs.onSurfaceVariant;
    }
    final qty = (m['qty'] ?? '').toString().trim();
    final meta = [
      (m['category'] ?? '').toString().trim(),
      (m['location'] ?? '').toString().trim(),
    ].where((e) => e.isNotEmpty).join(' · ');
    return Card(
      key: ValueKey('pantry-item-$id'),
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: ListTile(
        onTap: () => _openPantryForm(initial: m),
        contentPadding: const EdgeInsets.fromLTRB(12, 6, 2, 6),
        title: Row(
          children: [
            Flexible(
              child: Text(
                (m['name'] ?? '').toString(),
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (qty.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(
                qty,
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: badgeColor,
                  ),
                ),
              ),
              if (meta.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    meta,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ),
              ] else
                const Spacer(),
            ],
          ),
        ),
        trailing: PopupMenuButton<String>(
          key: ValueKey('pantry-menu-$id'),
          tooltip: '更多',
          onSelected: (act) {
            if (act == 'edit') {
              _openPantryForm(initial: m);
            } else if (act == 'delete') {
              _confirmDeletePantry(m);
            }
          },
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'edit', child: Text('编辑')),
            PopupMenuItem(value: 'delete', child: Text('删除')),
          ],
        ),
      ),
    );
  }

  Future<void> _openPantryForm({Map<String, dynamic>? initial}) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _PantryFormSheet(state: _state, initial: initial),
    );
    if (saved == true && mounted) {
      _snack(initial == null ? '已添加到库存' : '已保存');
    }
  }

  Future<void> _confirmDeletePantry(Map<String, dynamic> m) async {
    final ok = await _confirmDelete(
      title: '删除食材',
      content: '确定把「${m['name'] ?? ''}」从库存里删除吗？',
      confirmLabel: '删除',
    );
    if (!ok || !mounted) return;
    await _runAction(
      () => _state.deletePantryItem(m['id'].toString()),
      okMessage: '已删除',
      failPrefix: '删除失败',
    );
  }

  // ---------------------------------------------------------------------------
  // 识图入库
  // ---------------------------------------------------------------------------

  Future<ImageSource?> _askImageSource() {
    final cs = Theme.of(context).colorScheme;
    return showModalBottomSheet<ImageSource>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '识图入库',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                '拍小票、购物清单或食材照片，识别后勾选确认才会入库',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              const SizedBox(height: 8),
              ListTile(
                key: const ValueKey('pantry-source-camera'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.camera_alt_outlined, color: cs.primary),
                title: const Text('拍照'),
                onTap: () => Navigator.pop(ctx, ImageSource.camera),
              ),
              ListTile(
                key: const ValueKey('pantry-source-gallery'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.photo_library_outlined,
                  color: cs.primary,
                ),
                title: const Text('从相册选择'),
                onTap: () => Navigator.pop(ctx, ImageSource.gallery),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _recognizeErrorText(ApiException e) {
    if (e.statusCode == 429) {
      return '识别次数已用完或操作太频繁，请稍后再试，或手动添加食材';
    }
    if (e.statusCode == 502 || e.statusCode == 503 || e.statusCode == 504) {
      return '识别服务暂时不可用，请换一张更清晰的图片重试，或手动添加';
    }
    final msg = e.message.trim();
    return '识别失败：${msg.isEmpty ? '请稍后重试或手动添加' : msg}';
  }

  Future<void> _recognizePantry() async {
    if (_recognizing) return;
    final source = await _askImageSource();
    if (source == null || !mounted) return;
    final picker = widget.picker;
    final XFile? file;
    try {
      file = picker != null
          ? await picker(source)
          : await _imagePicker.pickImage(
              source: source,
              maxWidth: 1600,
              maxHeight: 1600,
              imageQuality: 80,
            );
    } catch (_) {
      _snack('无法打开相机或相册，请检查权限后重试');
      return;
    }
    if (file == null || !mounted) return;

    setState(() => _recognizing = true);
    try {
      final List<int> bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (_) {
        _snack('读取图片失败，请重试');
        return;
      }
      if (bytes.isEmpty) {
        _snack('未读取到图片内容，请换一张图片重试');
        return;
      }
      if (bytes.length > kRecognizeMaxImageBytes) {
        _snack('图片超过 2MB，请裁剪或换一张更清晰的图片后重试');
        return;
      }
      final Map<String, dynamic> res;
      try {
        final rec = widget.recognizer;
        res = rec != null
            ? await rec('pantry', base64Encode(bytes), mimeForImagePath(file.path))
            : await _state.client.recognizeFormImage(
                'pantry',
                base64Encode(bytes),
                mime: mimeForImagePath(file.path),
              );
      } on ApiException catch (e) {
        _snack(_recognizeErrorText(e));
        return;
      } catch (_) {
        _snack('识别失败：请稍后重试或手动添加');
        return;
      }
      if (!mounted) return;
      final outcome = RecognizeOutcome.fromResponse(res);
      if (outcome.items.isEmpty) {
        _snack('未识别到食材，请换一张更清晰的图片或手动填写');
        return;
      }
      // 结果已返回、弹层即将打开：先结束按钮上的「识别中」转圈，避免弹层期间页面承载无限动画。
      setState(() => _recognizing = false);
      final added = await showModalBottomSheet<int>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (ctx) => _RecognizeResultSheet(state: _state, outcome: outcome),
      );
      if (added != null && mounted) _snack('已入库 $added 件');
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  // ---------------------------------------------------------------------------
  // 菜谱
  // ---------------------------------------------------------------------------

  Widget _buildRecipesTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final list = _state.recipes.where(_notDeleted).toList();
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: const ValueKey('kitchen-recipes-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: [
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey('recipe-add'),
              onPressed: () => _openRecipeForm(),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('新建菜谱'),
            ),
          ),
          const SizedBox(height: 12),
          if (list.isEmpty)
            _emptyBox(
              cs,
              Icons.menu_book_outlined,
              '还没有菜谱',
              '把拿手菜记下来，下次不知道吃什么时翻一翻。',
            )
          else
            for (final r in list) _recipeCard(context, r),
        ],
      ),
    );
  }

  Widget _recipeCard(BuildContext context, Map<String, dynamic> r) {
    final cs = Theme.of(context).colorScheme;
    final id = r['id']?.toString() ?? '';
    final fav = _intOf(r['is_favorite']) == 1;
    final ings = parseIngredientsJson(r['ingredients_json']);
    final steps = _recipeSteps(r);
    final category = (r['category'] ?? '').toString().trim();
    final preview = steps.isEmpty ? '' : _displayStep(steps.first);
    return Card(
      key: ValueKey('recipe-card-$id'),
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: InkWell(
        onTap: () => _openRecipeDetail(r),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 4, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      (r['name'] ?? '').toString(),
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    key: ValueKey('recipe-fav-$id'),
                    tooltip: fav ? '取消收藏' : '收藏',
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      fav ? Icons.star_rounded : Icons.star_border_rounded,
                      color: fav ? Colors.amber.shade700 : cs.onSurfaceVariant,
                    ),
                    onPressed: () => _toggleFavorite(r, !fav),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (category.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: cs.primaryContainer.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          category,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: cs.onSecondaryContainer,
                          ),
                        ),
                      ),
                    Text(
                      '食材 ${ings.length} 种 · ${steps.length} 步',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (preview.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6, right: 8),
                  child: Text(
                    '做法：$preview',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _toggleFavorite(Map<String, dynamic> r, bool next) async {
    final id = r['id']?.toString() ?? '';
    try {
      final body = Map<String, dynamic>.from(r)..['is_favorite'] = next ? 1 : 0;
      await _state.saveRecipe(body);
    } catch (e) {
      if (!mounted) return;
      _snack('收藏操作失败：${kitchenErrorText(e)}（$id）');
    }
  }

  Future<void> _openRecipeForm({Map<String, dynamic>? initial}) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _RecipeFormSheet(state: _state, initial: initial),
    );
    if (saved == true && mounted) {
      _snack(initial == null ? '已添加菜谱' : '已保存菜谱');
    }
  }

  Future<void> _openRecipeDetail(Map<String, dynamic> r) async {
    final id = r['id']?.toString() ?? '';
    final act = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _RecipeDetailSheet(state: _state, recipe: r),
    );
    if (!mounted || act == null) return;
    final latest = _findById(_state.recipes, id) ?? r;
    if (act == 'edit') {
      await _openRecipeForm(initial: latest);
    } else if (act == 'delete') {
      final ok = await _confirmDelete(
        title: '删除菜谱',
        content: '确定删除「${latest['name'] ?? ''}」吗？已排的餐单不会被删除。',
        confirmLabel: '删除',
      );
      if (!ok || !mounted) return;
      await _runAction(
        () => _state.deleteRecipe(id),
        okMessage: '已删除菜谱',
        failPrefix: '删除失败',
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 餐单
  // ---------------------------------------------------------------------------

  Widget _buildMealsTab(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final days = nextDays(_today, 7);
    final selStr = formatDate(_selectedDay);
    final plans = _state.mealPlans
        .where(
          (m) =>
              _notDeleted(m) && (m['plan_date']?.toString() ?? '') == selStr,
        )
        .toList();
    final known = <String>{};
    for (final p in plans) {
      final t = (p['meal_type'] ?? '').toString();
      if (kMealTypes.contains(t)) known.add(t);
    }
    final others = plans
        .where((p) => !kMealTypes.contains((p['meal_type'] ?? '').toString()))
        .toList();

    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView(
        key: const ValueKey('kitchen-meals-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
        children: [
          SizedBox(
            height: 72,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: days.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (ctx, i) {
                final d = days[i];
                final selected = formatDate(d) == selStr;
                return _dayChip(cs, d, selected, () {
                  setState(() => _selectedDay = d);
                });
              },
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${dayShortLabel(_selectedDay, _today)} · ${weekdayLabel(_selectedDay)}',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      selStr,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              FilledButton.icon(
                key: const ValueKey('meal-add'),
                onPressed: () => _openMealForm(planDate: _selectedDay),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('排一餐'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (plans.isEmpty)
            _emptyBox(
              cs,
              Icons.restaurant_outlined,
              '这天还没有排餐',
              '点「排一餐」安排早餐、午餐或晚餐，也可以关联已有菜谱。',
            )
          else ...[
            for (final t in kMealTypes)
              ..._mealSection(
                context,
                t,
                plans.where((p) => p['meal_type']?.toString() == t).toList(),
              ),
            ..._mealSection(context, 'other', others),
          ],
        ],
      ),
    );
  }

  Widget _dayChip(
    ColorScheme cs,
    DateTime d,
    bool selected,
    VoidCallback onTap,
  ) {
    final label = dayShortLabel(d, _today);
    return InkWell(
      key: ValueKey('meal-day-${formatDate(d)}'),
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        width: 58,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        decoration: BoxDecoration(
          color: selected ? cs.primary : cs.surface,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? cs.primary : cs.outlineVariant),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: selected ? cs.onPrimary : cs.onSurface,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              monthDayLabel(d),
              style: TextStyle(
                fontSize: 11,
                color: selected
                    ? cs.onPrimary.withValues(alpha: 0.9)
                    : cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _mealIcon(String type, ColorScheme cs) {
    switch (type) {
      case 'breakfast':
        return Icon(Icons.free_breakfast_outlined, size: 16, color: cs.primary);
      case 'lunch':
        return Icon(Icons.lunch_dining_outlined, size: 16, color: cs.primary);
      case 'dinner':
        return Icon(Icons.dinner_dining_outlined, size: 16, color: cs.primary);
      default:
        return Icon(Icons.restaurant_outlined, size: 16, color: cs.primary);
    }
  }

  List<Widget> _mealSection(
    BuildContext context,
    String type,
    List<Map<String, dynamic>> plans,
  ) {
    if (plans.isEmpty) return const [];
    final cs = Theme.of(context).colorScheme;
    plans.sort(
      (a, b) => (a['created_at']?.toString() ?? '').compareTo(
        b['created_at']?.toString() ?? '',
      ),
    );
    final label = type == 'other' ? '其他' : mealTypeLabel(type);
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(2, 8, 2, 6),
        child: Row(
          children: [
            _mealIcon(type, cs),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '${plans.length}',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
      for (final p in plans) _mealCard(context, p),
    ];
  }

  Widget _mealCard(BuildContext context, Map<String, dynamic> p) {
    final cs = Theme.of(context).colorScheme;
    final id = p['id']?.toString() ?? '';
    final rid = (p['recipe_id'] ?? '').toString().trim();
    final linked = rid.isEmpty ? null : _findById(_state.recipes, rid);
    final linkedName = linked == null ? '' : (linked['name'] ?? '').toString();
    final notes = (p['notes'] ?? '').toString().trim();
    final hasSub = linkedName.isNotEmpty || notes.isNotEmpty;
    return Card(
      key: ValueKey('meal-card-$id'),
      margin: const EdgeInsets.only(bottom: 8),
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
      ),
      child: ListTile(
        onTap: () => _openMealForm(
          planDate: parseDateText(p['plan_date']?.toString()) ?? _selectedDay,
          initial: p,
        ),
        contentPadding: const EdgeInsets.fromLTRB(12, 2, 2, 2),
        title: Text(
          (p['title'] ?? '').toString(),
          style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
        ),
        subtitle: !hasSub
            ? null
            : Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (linkedName.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.menu_book_outlined,
                            size: 13,
                            color: cs.primary,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              linkedName,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    if (notes.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          notes,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
        trailing: IconButton(
          key: ValueKey('meal-delete-$id'),
          tooltip: '删除这一餐',
          icon: const Icon(Icons.delete_outline, size: 20),
          onPressed: () => _confirmDeleteMeal(p),
        ),
      ),
    );
  }

  Future<void> _openMealForm({
    required DateTime planDate,
    Map<String, dynamic>? initial,
  }) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => _MealPlanFormSheet(
        state: _state,
        initial: initial,
        initialDate: planDate,
      ),
    );
    if (saved == true && mounted) {
      _snack(initial == null ? '已排好这一餐' : '已保存');
    }
  }

  Future<void> _confirmDeleteMeal(Map<String, dynamic> p) async {
    final ok = await _confirmDelete(
      title: '删除这一餐',
      content: '确定删除「${p['title'] ?? ''}」吗？',
      confirmLabel: '删除',
    );
    if (!ok || !mounted) return;
    await _runAction(
      () => _state.deleteMealPlan(p['id'].toString()),
      okMessage: '已删除这一餐',
      failPrefix: '删除失败',
    );
  }
}

// -----------------------------------------------------------------------------
// 库存表单
// -----------------------------------------------------------------------------

class _PantryFormSheet extends StatefulWidget {
  const _PantryFormSheet({required this.state, this.initial});

  final AppState state;
  final Map<String, dynamic>? initial;

  @override
  State<_PantryFormSheet> createState() => _PantryFormSheetState();
}

class _PantryFormSheetState extends State<_PantryFormSheet> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _qty;
  late final TextEditingController _category;
  late final TextEditingController _location;
  late final TextEditingController _note;
  late final TextEditingController _expiryCtrl;
  DateTime? _expiry;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final m = widget.initial;
    _name = TextEditingController(text: m?['name']?.toString() ?? '');
    _qty = TextEditingController(text: m?['qty']?.toString() ?? '');
    _category = TextEditingController(text: m?['category']?.toString() ?? '');
    _location = TextEditingController(text: m?['location']?.toString() ?? '');
    _note = TextEditingController(text: m?['note']?.toString() ?? '');
    _expiry = parseDateText(m?['expiry_date']?.toString());
    _expiryCtrl = TextEditingController(
      text: _expiry == null ? '' : formatDate(_expiry!),
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _qty.dispose();
    _category.dispose();
    _location.dispose();
    _note.dispose();
    _expiryCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickExpiry() async {
    final now = dateOnly(DateTime.now());
    final first = DateTime(now.year - 5);
    final last = DateTime(now.year + 20, 12, 31);
    final initial = _expiry == null
        ? now
        : (_expiry!.isBefore(first)
              ? first
              : (_expiry!.isAfter(last) ? last : _expiry!));
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: '选择到期日',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _expiry = dateOnly(picked);
      _expiryCtrl.text = formatDate(_expiry!);
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final body = buildPantryItemBody(
      id: widget.initial?['id']?.toString(),
      name: _name.text,
      qty: _qty.text,
      category: _category.text,
      expiryDate: _expiry == null ? '' : formatDate(_expiry!),
      location: _location.text,
      note: _note.text,
    );
    try {
      await widget.state.savePantryItem(body);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：${kitchenErrorText(e)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final editing = widget.initial != null;
    final category = _category.text.trim();
    final location = _location.text.trim();
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.9,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Form(
              key: _formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    editing ? '编辑食材' : '添加食材',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const ValueKey('pantry-name'),
                    controller: _name,
                    autofocus: !editing,
                    maxLength: 100,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '名称 *',
                      hintText: '例如：番茄',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    validator: (v) {
                      final t = (v ?? '').trim();
                      if (t.isEmpty) return '请填写食材名称';
                      if (t.length > 100) return '名称不能超过 100 字';
                      return null;
                    },
                  ),
                  const SizedBox(height: 10),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: TextFormField(
                          key: const ValueKey('pantry-qty'),
                          controller: _qty,
                          maxLength: 30,
                          decoration: const InputDecoration(
                            labelText: '数量（可选）',
                            hintText: '如 2个 / 500g',
                            border: OutlineInputBorder(),
                            counterText: '',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextFormField(
                          key: const ValueKey('pantry-expiry'),
                          controller: _expiryCtrl,
                          readOnly: true,
                          onTap: _saving ? null : _pickExpiry,
                          decoration: InputDecoration(
                            labelText: '到期日',
                            hintText: '未设置',
                            border: const OutlineInputBorder(),
                            suffixIcon: _expiry == null
                                ? const Icon(Icons.event_outlined, size: 18)
                                : IconButton(
                                    key: const ValueKey('pantry-expiry-clear'),
                                    tooltip: '清除到期日',
                                    icon: const Icon(Icons.close, size: 16),
                                    onPressed: _saving
                                        ? null
                                        : () => setState(() {
                                            _expiry = null;
                                            _expiryCtrl.clear();
                                          }),
                                  ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const ValueKey('pantry-category'),
                    controller: _category,
                    maxLength: 20,
                    decoration: const InputDecoration(
                      labelText: '分类（可选）',
                      hintText: '如 蔬菜',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final c in kPantryCategories)
                        ChoiceChip(
                          label: Text(c, style: const TextStyle(fontSize: 12)),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          selected: category == c,
                          onSelected: _saving
                              ? null
                              : (on) => setState(
                                  () => _category.text = on ? c : '',
                                ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const ValueKey('pantry-location'),
                    controller: _location,
                    maxLength: 20,
                    decoration: const InputDecoration(
                      labelText: '存放位置（可选）',
                      hintText: '如 冷藏',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final l in kPantryLocations)
                        ChoiceChip(
                          label: Text(l, style: const TextStyle(fontSize: 12)),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          selected: location == l,
                          onSelected: _saving
                              ? null
                              : (on) => setState(
                                  () => _location.text = on ? l : '',
                                ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const ValueKey('pantry-note'),
                    controller: _note,
                    maxLines: 2,
                    maxLength: 500,
                    decoration: const InputDecoration(
                      labelText: '备注（可选）',
                      hintText: '如：昨天买的 / 已开封',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _error!,
                        style: TextStyle(color: cs.error, fontSize: 12.5),
                      ),
                    ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('pantry-save'),
                      onPressed: _saving ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check, size: 18),
                      label: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 识图结果确认弹层
// -----------------------------------------------------------------------------

class _RecognizeResultSheet extends StatefulWidget {
  const _RecognizeResultSheet({required this.state, required this.outcome});

  final AppState state;
  final RecognizeOutcome outcome;

  @override
  State<_RecognizeResultSheet> createState() => _RecognizeResultSheetState();
}

class _RecognizeResultSheetState extends State<_RecognizeResultSheet> {
  late final List<bool> _selected;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _selected = List<bool>.filled(widget.outcome.items.length, true);
  }

  List<Map<String, dynamic>> _selectedItems() {
    final out = <Map<String, dynamic>>[];
    for (var i = 0; i < widget.outcome.items.length; i++) {
      if (!_selected[i]) continue;
      final row = widget.outcome.items[i];
      final body = buildPantryItemBody(
        name: row['name'] ?? '',
        qty: row['qty'],
        category: row['category'],
        expiryDate: row['expiry_date'],
        location: row['location'],
      );
      if (((body['name'] as String?) ?? '').trim().isEmpty) continue;
      out.add(body);
    }
    return out;
  }

  Future<void> _confirm() async {
    if (_saving) return;
    final items = _selectedItems();
    if (items.isEmpty) {
      setState(() => _error = '请至少勾选一件食材');
      return;
    }
    if (items.length > 50) {
      setState(() => _error = '单次最多入库 50 件，请少勾选一些或分批入库');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final res = await widget.state.addPantryItemsBatch(items);
      if (!mounted) return;
      final rawAdded = res['added'];
      final rawItems = res['items'];
      final added = rawAdded is num
          ? rawAdded.toInt()
          : (rawItems is List ? rawItems.length : 0);
      if (added <= 0) {
        final errors = res['errors'];
        var reason = '';
        if (errors is List && errors.isNotEmpty && errors.first is Map) {
          reason = ((errors.first as Map)['reason'] ?? '').toString().trim();
        }
        setState(() {
          _saving = false;
          _error = reason.isEmpty ? '没有食材入库，请检查后重试' : '没有食材入库：$reason';
        });
        return;
      }
      Navigator.of(context).pop(added);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '入库失败：${kitchenErrorText(e)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final items = widget.outcome.items;
    final selectedCount = _selected.where((e) => e).length;
    final allSelected = selectedCount == items.length;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.85,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '识别结果',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.bold),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('recognize-toggle-all'),
                      onPressed: _saving
                          ? null
                          : () => setState(() {
                              for (var i = 0; i < _selected.length; i++) {
                                _selected[i] = !allSelected;
                              }
                            }),
                      child: Text(allSelected ? '取消全选' : '全选'),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Text(
                  '共识别 ${items.length} 件，勾选并确认后才会入库；名称有误可取消勾选后手动添加。',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ),
              if (widget.outcome.warnings.isNotEmpty)
                Container(
                  margin: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final w in widget.outcome.warnings)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 2),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.warning_amber_rounded,
                                size: 14,
                                color: Colors.orange.shade800,
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  w,
                                  style: TextStyle(
                                    fontSize: 12,
                                    height: 1.35,
                                    color: Colors.orange.shade800,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  itemCount: items.length,
                  itemBuilder: (ctx, i) {
                    final row = items[i];
                    final name = (row['name'] ?? '').trim();
                    final qty = (row['qty'] ?? '').trim();
                    final meta = [
                      row['category'],
                      row['expiry_date'],
                      row['location'],
                    ]
                        .map((e) => (e ?? '').trim())
                        .where((e) => e.isNotEmpty)
                        .join(' · ');
                    return CheckboxListTile(
                      key: ValueKey('recognize-item-$i'),
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _selected[i],
                      onChanged: _saving
                          ? null
                          : (v) => setState(() => _selected[i] = v ?? false),
                      title: Text(
                        qty.isEmpty ? name : '$name × $qty',
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: meta.isEmpty
                          ? null
                          : Text(
                              meta,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                    );
                  },
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                  child: Text(
                    _error!,
                    style: TextStyle(color: cs.error, fontSize: 12.5),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton.icon(
                  key: const ValueKey('recognize-confirm'),
                  onPressed: _saving ? null : _confirm,
                  icon: _saving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check, size: 18),
                  label: Text(
                    _saving ? '入库中…' : '确认入库（$selectedCount）',
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 菜谱表单
// -----------------------------------------------------------------------------

class _IngredientRow {
  _IngredientRow([String name = '', String qty = ''])
    : name = TextEditingController(text: name),
      qty = TextEditingController(text: qty);

  final TextEditingController name;
  final TextEditingController qty;

  void dispose() {
    name.dispose();
    qty.dispose();
  }
}

class _RecipeFormSheet extends StatefulWidget {
  const _RecipeFormSheet({required this.state, this.initial});

  final AppState state;
  final Map<String, dynamic>? initial;

  @override
  State<_RecipeFormSheet> createState() => _RecipeFormSheetState();
}

class _RecipeFormSheetState extends State<_RecipeFormSheet> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _category;
  late final TextEditingController _steps;
  late final TextEditingController _notes;
  late final List<_IngredientRow> _rows;
  late bool _favorite;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final m = widget.initial;
    _name = TextEditingController(text: m?['name']?.toString() ?? '');
    _category = TextEditingController(text: m?['category']?.toString() ?? '');
    _steps = TextEditingController(text: m?['steps']?.toString() ?? '');
    _notes = TextEditingController(text: m?['notes']?.toString() ?? '');
    _favorite = _intOf(m?['is_favorite']) == 1;
    final ings = parseIngredientsJson(m?['ingredients_json']);
    _rows = ings.isEmpty
        ? [_IngredientRow()]
        : [for (final e in ings) _IngredientRow(e['name'] ?? '', e['qty'] ?? '')];
  }

  @override
  void dispose() {
    _name.dispose();
    _category.dispose();
    _steps.dispose();
    _notes.dispose();
    for (final r in _rows) {
      r.dispose();
    }
    super.dispose();
  }

  void _addRow() {
    if (_rows.length >= 30) {
      setState(() => _error = '食材最多 30 条');
      return;
    }
    setState(() {
      _error = null;
      _rows.add(_IngredientRow());
    });
  }

  void _removeRow(int i) {
    if (_rows.length <= 1) return;
    final row = _rows.removeAt(i);
    row.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final ingredients = <Map<String, String>>[];
    for (final r in _rows) {
      final name = r.name.text.trim();
      if (name.isEmpty) continue;
      ingredients.add({'name': name, 'qty': r.qty.text.trim()});
    }
    if (ingredients.length > 30) {
      setState(() => _error = '食材最多 30 条');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final body = buildRecipeBody(
      id: widget.initial?['id']?.toString(),
      name: _name.text,
      category: _category.text,
      ingredients: ingredients,
      steps: _steps.text,
      notes: _notes.text,
      isFavorite: _favorite,
    );
    try {
      await widget.state.saveRecipe(body);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：${kitchenErrorText(e)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final editing = widget.initial != null;
    final category = _category.text.trim();
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.9,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Form(
              key: _formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    editing ? '编辑菜谱' : '新建菜谱',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const ValueKey('recipe-name'),
                    controller: _name,
                    autofocus: !editing,
                    maxLength: 100,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '名称 *',
                      hintText: '例如：番茄炒蛋',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    validator: (v) {
                      final t = (v ?? '').trim();
                      if (t.isEmpty) return '请填写菜谱名称';
                      if (t.length > 100) return '名称不能超过 100 字';
                      return null;
                    },
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const ValueKey('recipe-category'),
                    controller: _category,
                    maxLength: 20,
                    decoration: const InputDecoration(
                      labelText: '分类（可选）',
                      hintText: '如 家常菜',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final c in kRecipeCategories)
                        ChoiceChip(
                          label: Text(c, style: const TextStyle(fontSize: 12)),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          selected: category == c,
                          onSelected: _saving
                              ? null
                              : (on) => setState(
                                  () => _category.text = on ? c : '',
                                ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Text(
                        '食材',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const Spacer(),
                      TextButton.icon(
                        key: const ValueKey('recipe-add-ingredient'),
                        onPressed: _saving ? null : _addRow,
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text('添加食材'),
                      ),
                    ],
                  ),
                  for (var i = 0; i < _rows.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextFormField(
                              key: ValueKey('recipe-ing-name-$i'),
                              controller: _rows[i].name,
                              maxLength: 60,
                              textInputAction: TextInputAction.next,
                              decoration: InputDecoration(
                                labelText: '食材 ${i + 1}',
                                hintText: '如 番茄',
                                border: const OutlineInputBorder(),
                                isDense: true,
                                counterText: '',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 2,
                            child: TextFormField(
                              key: ValueKey('recipe-ing-qty-$i'),
                              controller: _rows[i].qty,
                              maxLength: 30,
                              decoration: const InputDecoration(
                                labelText: '数量',
                                hintText: '如 2个',
                                border: OutlineInputBorder(),
                                isDense: true,
                                counterText: '',
                              ),
                            ),
                          ),
                          IconButton(
                            key: ValueKey('recipe-ing-del-$i'),
                            tooltip: '删除这一行',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(
                              Icons.remove_circle_outline,
                              size: 20,
                            ),
                            onPressed: _saving || _rows.length <= 1
                                ? null
                                : () => setState(() => _removeRow(i)),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 4),
                  TextFormField(
                    key: const ValueKey('recipe-steps'),
                    controller: _steps,
                    maxLines: 5,
                    minLines: 3,
                    maxLength: 4000,
                    decoration: const InputDecoration(
                      labelText: '做法步骤（一行一步）',
                      hintText: '番茄切块\n鸡蛋打散\n热锅下油…',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 6),
                  TextFormField(
                    key: const ValueKey('recipe-notes'),
                    controller: _notes,
                    maxLines: 2,
                    decoration: const InputDecoration(
                      labelText: '备注（可选）',
                      hintText: '如：孩子不吃辣 / 火候要点',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _error!,
                        style: TextStyle(color: cs.error, fontSize: 12.5),
                      ),
                    ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('recipe-save'),
                      onPressed: _saving ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check, size: 18),
                      label: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 菜谱详情 + 看缺什么
// -----------------------------------------------------------------------------

class _RecipeDetailSheet extends StatefulWidget {
  const _RecipeDetailSheet({required this.state, required this.recipe});

  final AppState state;
  final Map<String, dynamic> recipe;

  @override
  State<_RecipeDetailSheet> createState() => _RecipeDetailSheetState();
}

class _RecipeDetailSheetState extends State<_RecipeDetailSheet> {
  KitchenMissingInfo? _info;
  bool _loading = false;
  bool _adding = false;
  bool _added = false;
  String? _error;

  String get _recipeId => widget.recipe['id']?.toString() ?? '';

  Future<void> _checkMissing() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _info = null;
      _added = false;
    });
    try {
      final res = await widget.state.analyzeRecipeMissing(_recipeId);
      if (!mounted) return;
      setState(() {
        _info = parseMissingResult(res);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '分析失败：${kitchenErrorText(e)}';
      });
    }
  }

  void _toast(String msg) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _addToShopping() async {
    final info = _info;
    if (_adding || _loading || info == null || info.missing.isEmpty) return;
    setState(() {
      _adding = true;
      _error = null;
    });
    try {
      final res = await widget.state.addRecipeMissingToShopping(_recipeId);
      if (!mounted) return;
      final added = res['added'] is List ? (res['added'] as List).length : 0;
      final skipped = res['skipped'] is List
          ? (res['skipped'] as List).length
          : 0;
      setState(() {
        _adding = false;
        _added = true;
      });
      _toast('已加入 $added 件到购物清单（$skipped 件已在清单里）');
    } catch (e) {
      if (!mounted) return;
      setState(() => _adding = false);
      _toast('加入购物清单失败：${kitchenErrorText(e)}');
    }
  }

  String _haveLine(Map<String, dynamic> h) {
    final name = (h['name'] ?? '').toString().trim();
    final matched = (h['matched'] ?? '').toString().trim();
    final via = missingViaLabel(h['via']?.toString());
    final extra = [
      if (matched.isNotEmpty && matched != name) '库存：$matched',
      if (via.isNotEmpty) via,
    ].join(' · ');
    return extra.isEmpty ? '$name ✓' : '$name ✓（$extra）';
  }

  String _missingLine(Map<String, dynamic> m) {
    final name = (m['name'] ?? '').toString().trim();
    final qty = (m['qty'] ?? '').toString().trim();
    return qty.isEmpty ? name : '$name $qty';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = widget.recipe;
    final name = (r['name'] ?? '').toString();
    final category = (r['category'] ?? '').toString().trim();
    final fav = _intOf(r['is_favorite']) == 1;
    final ings = parseIngredientsJson(r['ingredients_json']);
    final steps = _recipeSteps(r);
    final notes = (r['notes'] ?? '').toString().trim();
    final info = _info;
    final canAdd = info != null && !info.missing.isEmpty && !_added;
    final hintStyle = TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant);

    Widget label(String text, [String trailing = '']) => Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Text(
            text,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: cs.onSurfaceVariant,
            ),
          ),
          if (trailing.isNotEmpty) ...[
            const SizedBox(width: 6),
            Text(trailing, style: hintStyle),
          ],
        ],
      ),
    );

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.9,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 4, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  name,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              if (fav) ...[
                                const SizedBox(width: 6),
                                Icon(
                                  Icons.star_rounded,
                                  size: 18,
                                  color: Colors.amber.shade700,
                                ),
                              ],
                            ],
                          ),
                          if (category.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                category,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: cs.primary,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('recipe-edit'),
                      tooltip: '编辑菜谱',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () => Navigator.pop(context, 'edit'),
                    ),
                    IconButton(
                      key: const ValueKey('recipe-delete'),
                      tooltip: '删除菜谱',
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => Navigator.pop(context, 'delete'),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      label('食材清单', '${ings.length} 种'),
                      if (ings.isEmpty)
                        Text('还没有填写食材', style: hintStyle)
                      else
                        for (final ing in ings)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 5),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Icon(
                                    Icons.circle,
                                    size: 5,
                                    color: cs.primary,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    formatIngredient(ing),
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      height: 1.4,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      const SizedBox(height: 12),
                      label('做法步骤', '${steps.length} 步'),
                      if (steps.isEmpty)
                        Text('还没有填写步骤', style: hintStyle)
                      else
                        for (var i = 0; i < steps.length; i++)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SizedBox(
                                  width: 22,
                                  child: Text(
                                    '${i + 1}.',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                      color: cs.primary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    _displayStep(steps[i]),
                                    style: const TextStyle(
                                      fontSize: 13.5,
                                      height: 1.45,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      if (notes.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        label('备注'),
                        Text(
                          notes,
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.45,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          key: const ValueKey('recipe-missing'),
                          onPressed: _loading ? null : _checkMissing,
                          icon: _loading
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.fact_check_outlined, size: 18),
                          label: Text(_loading ? '正在核对…' : '看缺什么'),
                        ),
                      ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.error_outline, size: 16, color: cs.error),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _error!,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    height: 1.35,
                                    color: cs.error,
                                  ),
                                ),
                              ),
                              TextButton(
                                key: const ValueKey('recipe-missing-retry'),
                                onPressed: _loading ? null : _checkMissing,
                                child: const Text('重试'),
                              ),
                            ],
                          ),
                        ),
                      if (info != null)
                        Container(
                          width: double.infinity,
                          margin: const EdgeInsets.only(top: 10),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest.withValues(
                              alpha: 0.45,
                            ),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '已有食材（${info.have.length}）',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Colors.green.shade700,
                                ),
                              ),
                              const SizedBox(height: 6),
                              if (info.have.isEmpty)
                                Text('库存里还没有匹配到这些食材', style: hintStyle)
                              else
                                for (final h in info.have)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 5),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 1,
                                          ),
                                          child: Icon(
                                            Icons.check_circle,
                                            size: 15,
                                            color: Colors.green.shade700,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            _haveLine(h),
                                            style: const TextStyle(
                                              fontSize: 13,
                                              height: 1.4,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              const SizedBox(height: 10),
                              Text(
                                '缺少食材（${info.missing.length}）',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: info.missing.isEmpty
                                      ? Colors.green.shade700
                                      : cs.error,
                                ),
                              ),
                              const SizedBox(height: 6),
                              if (info.missing.isEmpty)
                                Row(
                                  children: [
                                    Icon(
                                      Icons.check_circle_outline,
                                      size: 16,
                                      color: Colors.green.shade700,
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        '材料齐全，可以开做了',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: Colors.green.shade700,
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              else
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final m in info.missing)
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: cs.error.withValues(
                                            alpha: 0.08,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                          border: Border.all(
                                            color: cs.error.withValues(
                                              alpha: 0.35,
                                            ),
                                          ),
                                        ),
                                        child: Text(
                                          _missingLine(m),
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                            color: cs.error,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              if (info.warnings.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                for (final w in info.warnings)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 2),
                                    child: Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Padding(
                                          padding: const EdgeInsets.only(
                                            top: 1,
                                          ),
                                          child: Icon(
                                            Icons.info_outline,
                                            size: 14,
                                            color: Colors.orange.shade800,
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        Expanded(
                                          child: Text(
                                            w,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              height: 1.35,
                                              color: Colors.orange.shade800,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                              if (info.aiUsed)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(
                                    'AI 已辅助归一食材名称',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey('recipe-add-shopping'),
                    onPressed: (_loading || _adding || !canAdd)
                        ? null
                        : _addToShopping,
                    icon: _adding
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            _added
                                ? Icons.check_circle_outline
                                : Icons.add_shopping_cart,
                            size: 18,
                          ),
                    label: Text(
                      _adding
                          ? '加入中…'
                          : (_added ? '已加入购物清单' : '把缺料加入购物清单'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// 餐单表单
// -----------------------------------------------------------------------------

class _MealPlanFormSheet extends StatefulWidget {
  const _MealPlanFormSheet({
    required this.state,
    required this.initialDate,
    this.initial,
  });

  final AppState state;
  final DateTime initialDate;
  final Map<String, dynamic>? initial;

  @override
  State<_MealPlanFormSheet> createState() => _MealPlanFormSheetState();
}

class _MealPlanFormSheetState extends State<_MealPlanFormSheet> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _title;
  late final TextEditingController _notes;
  late DateTime _date;
  late String _mealType;
  String _recipeId = '';
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final m = widget.initial;
    _title = TextEditingController(text: m?['title']?.toString() ?? '');
    _notes = TextEditingController(text: m?['notes']?.toString() ?? '');
    _date =
        parseDateText(m?['plan_date']?.toString()) ??
        dateOnly(widget.initialDate);
    final mt = (m?['meal_type'] ?? 'dinner').toString();
    _mealType = kMealTypes.contains(mt) ? mt : 'dinner';
    final rid = (m?['recipe_id'] ?? '').toString().trim();
    _recipeId = rid;
  }

  @override
  void dispose() {
    _title.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = dateOnly(DateTime.now());
    final first = DateTime(now.year - 1, 1, 1);
    final last = DateTime(now.year + 2, 12, 31);
    final initial = _date.isBefore(first)
        ? first
        : (_date.isAfter(last) ? last : _date);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: '选择排餐日期',
    );
    if (picked == null || !mounted) return;
    setState(() => _date = dateOnly(picked));
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final body = buildMealPlanBody(
      id: widget.initial?['id']?.toString(),
      planDate: _date,
      mealType: _mealType,
      title: _title.text,
      recipeId: _recipeId,
      notes: _notes.text,
    );
    try {
      await widget.state.saveMealPlan(body);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = '保存失败：${kitchenErrorText(e)}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final editing = widget.initial != null;
    final recipes = widget.state.recipes.where(_notDeleted).toList();
    final hasRecipe = recipes.any((r) => r['id']?.toString() == _recipeId);
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.9,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Form(
              key: _formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    editing ? '编辑这一餐' : '排一餐',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  InkWell(
                    key: const ValueKey('meal-date'),
                    borderRadius: BorderRadius.circular(4),
                    onTap: _saving ? null : _pickDate,
                    child: InputDecorator(
                      decoration: const InputDecoration(
                        labelText: '日期',
                        border: OutlineInputBorder(),
                        suffixIcon: Icon(Icons.calendar_today_outlined, size: 18),
                      ),
                      child: Text(
                        '${formatDate(_date)} · ${dayShortLabel(_date, DateTime.now())}',
                        style: const TextStyle(fontSize: 14),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '餐次',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final t in kMealTypes)
                        ChoiceChip(
                          key: ValueKey('meal-type-$t'),
                          label: Text(mealTypeLabel(t)),
                          selected: _mealType == t,
                          onSelected: _saving
                              ? null
                              : (on) {
                                  if (on) setState(() => _mealType = t);
                                },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  if (recipes.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        '还没有菜谱，可先在「菜谱」页新建再来关联；也可以直接手填标题。',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  DropdownButtonFormField<String>(
                    key: ValueKey(editing ? 'meal-recipe-edit' : 'meal-recipe'),
                    initialValue: hasRecipe ? _recipeId : '',
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: '关联菜谱（可选）',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      const DropdownMenuItem(
                        value: '',
                        child: Text('不关联菜谱'),
                      ),
                      for (final r in recipes)
                        DropdownMenuItem(
                          value: r['id'].toString(),
                          child: Text(
                            (r['name'] ?? '').toString(),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) {
                            final id = v ?? '';
                            setState(() {
                              _recipeId = id;
                              if (id.isNotEmpty) {
                                final r = _findById(recipes, id);
                                if (r != null) {
                                  _title.text = (r['name'] ?? '').toString();
                                }
                              }
                            });
                          },
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const ValueKey('meal-title'),
                    controller: _title,
                    maxLength: 100,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '标题 *',
                      hintText: '例如：番茄炒蛋',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                    validator: (v) {
                      final t = (v ?? '').trim();
                      if (t.isEmpty) return '请填写这一餐的标题';
                      return null;
                    },
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const ValueKey('meal-notes'),
                    controller: _notes,
                    maxLines: 2,
                    maxLength: 500,
                    decoration: const InputDecoration(
                      labelText: '备注（可选）',
                      hintText: '如：少放盐 / 家人一起吃',
                      border: OutlineInputBorder(),
                      counterText: '',
                    ),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        _error!,
                        style: TextStyle(color: cs.error, fontSize: 12.5),
                      ),
                    ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      key: const ValueKey('meal-save'),
                      onPressed: _saving ? null : _save,
                      icon: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check, size: 18),
                      label: Text(_saving ? '保存中…' : '保存'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
