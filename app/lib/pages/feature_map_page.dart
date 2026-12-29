// LifeOS v2.0 · 功能地图（方案 §4.5.7 C）→ v2.3 统一命名为「全部功能」页面形态
//
// 按角色分组列出全部功能：每项标注适用角色与前置条件（需要什么模式 / 开关），
// 并提供一键开启（切换 sceneMode 或打开健康数据 / 厨房显示开关）；顶部可搜索、可切换角色筛选，
// 并展示当前角色。v2.3 H3：与首页「全部功能 ›」底部面板 /「我的 → 个人工具」/ 长辈版「更多工具」
// 是同一目的地（全部功能目录）；本页保留角色筛选与开启条件能力，条目 key 沿用 feature_map_*。
import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_state.dart';
import '../services/kitchen_feature_flag.dart';
import '../utils/feature_catalog.dart';
import '../widgets/home/home_sheets.dart' show openFeatureCatalogItem;

class FeatureMapPage extends StatefulWidget {
  const FeatureMapPage({
    super.key,
    required this.state,
    this.kitchenFlag,
  });

  final AppState state;
  final KitchenFeatureFlag? kitchenFlag;

  @override
  State<FeatureMapPage> createState() => _FeatureMapPageState();
}

class _FeatureMapPageState extends State<FeatureMapPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  String _filter = FeatureRoles.all;
  late final KitchenFeatureFlag _kitchenFlag;

  @override
  void initState() {
    super.initState();
    _kitchenFlag = widget.kitchenFlag ?? KitchenFeatureFlag.instance;
    _kitchenFlag.addListener(_onKitchenChanged);
    _kitchenFlag.ensureLoaded();
  }

  @override
  void dispose() {
    _kitchenFlag.removeListener(_onKitchenChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onKitchenChanged() {
    if (mounted) setState(() {});
  }

  String get _currentRole => featureRoleOfScene(widget.state.sceneMode);

  void _snack(String text) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
  }

  Future<void> _switchScene(String target) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('feature_map_switch_confirm'),
        title: Text('切换到${featureRoleModeLabel(target)}？'),
        content: const Text(
          '切换场景模式只会调整界面常用展示与功能推荐，不会改变账号权限或删除数据。',
        ),
        actions: [
          TextButton(
            key: const ValueKey('feature_map_switch_cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('feature_map_switch_ok'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认切换'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.state.saveMemberSettings(nextSceneMode: target);
    } catch (_) {
      // 本地已切换；云端同步失败不阻断。
    }
    if (!mounted) return;
    setState(() {});
    _snack('已切换到${featureRoleModeLabel(target)}');
  }

  Future<void> _enableMetrics() async {
    try {
      await widget.state.setEnableMetricsTracking(true);
    } catch (_) {}
    if (!mounted) return;
    setState(() {});
    _snack('已开启健康数据');
  }

  Future<void> _enableKitchen() async {
    try {
      await _kitchenFlag.setEnabled(true);
    } catch (_) {}
    if (!mounted) return;
    setState(() {});
    _snack('已开启厨房显示');
  }

  List<FeatureCatalogItem> _filteredItems() {
    final q = _query.trim().toLowerCase();
    final base = FeatureCatalog.forRole(_filter);
    if (q.isEmpty) return base;
    return base.where((it) {
      final hay = '${it.label} ${it.keywords} ${it.requirement} ${it.rolesLabel}'.toLowerCase();
      return hay.contains(q);
    }).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('全部功能')),
      body: SafeArea(
        top: false,
        child: AnimatedBuilder(
          animation: widget.state,
          builder: (context, _) {
            final currentRole = _currentRole;
            final items = _filteredItems();
            final fieldBorder = OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.7)),
            );
            return SingleChildScrollView(
              key: const ValueKey('feature_map_scroll'),
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                Container(
                  key: const ValueKey('feature_map_current_role'),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.explore_outlined, size: 18, color: cs.onPrimaryContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '当前模式：${featureRoleModeLabel(currentRole)}',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '这里列出全部功能、需要什么模式与前置条件，可按角色筛选并一键开启。',
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.35,
                                color: cs.onPrimaryContainer.withValues(alpha: 0.85),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const ValueKey('feature_map_search'),
                  controller: _searchCtrl,
                  textInputAction: TextInputAction.search,
                  onChanged: (v) => setState(() => _query = v),
                  style: const TextStyle(fontSize: 14),
                  decoration: InputDecoration(
                    hintText: '搜索功能，例如：课表 / 健康 / 家庭',
                    hintMaxLines: 1,
                    isDense: true,
                    filled: true,
                    fillColor: cs.surfaceContainerLow,
                    prefixIcon: Icon(Icons.search_rounded, size: 20, color: cs.onSurfaceVariant),
                    prefixIconConstraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: '清空搜索',
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                            },
                            icon: Icon(Icons.close_rounded, size: 18, color: cs.onSurfaceVariant),
                          ),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                    border: fieldBorder,
                    enabledBorder: fieldBorder,
                    focusedBorder: fieldBorder.copyWith(borderSide: BorderSide(color: cs.primary, width: 1.4)),
                  ),
                ),
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final role in FeatureRoles.filterOrder) ...[
                        ChoiceChip(
                          key: ValueKey('feature_map_filter_$role'),
                          label: Text(role == FeatureRoles.all ? '全部' : featureRoleLabel(role)),
                          selected: _filter == role,
                          visualDensity: VisualDensity.compact,
                          onSelected: (_) => setState(() => _filter = role),
                        ),
                        const SizedBox(width: 6),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                if (items.isEmpty)
                  Padding(
                    key: const ValueKey('feature_map_empty'),
                    padding: const EdgeInsets.symmetric(vertical: 30),
                    child: Column(
                      children: [
                        Icon(Icons.search_off_rounded, size: 36, color: cs.onSurfaceVariant),
                        const SizedBox(height: 8),
                        Text(
                          '没有找到匹配的功能',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: cs.onSurface),
                        ),
                      ],
                    ),
                  )
                else
                  for (final g in FeatureGroups.order)
                    if (items.any((it) => it.group == g)) ...[
                      Padding(
                        padding: const EdgeInsets.fromLTRB(2, 12, 2, 6),
                        child: Row(
                          children: [
                            Icon(FeatureGroups.icons[g], size: 15, color: cs.primary),
                            const SizedBox(width: 6),
                            Text(
                              '${FeatureGroups.labels[g]} · ${items.where((it) => it.group == g).length} 项',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                color: cs.onSurfaceVariant,
                                letterSpacing: 0.3,
                              ),
                            ),
                          ],
                        ),
                      ),
                      for (final it in items.where((it) => it.group == g)) _buildItem(context, it, currentRole),
                    ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildItem(BuildContext context, FeatureCatalogItem item, String currentRole) {
    final cs = Theme.of(context).colorScheme;
    final canUse = item.appliesTo(currentRole);
    final reqText = item.requirement.isEmpty ? '无特殊条件' : item.requirement;
    return Container(
      key: ValueKey('feature_map_item_${item.key}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(item.icon, size: 19, color: cs.onPrimaryContainer),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  item.label,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, height: 1.25),
                ),
                const SizedBox(height: 3),
                Text(
                  '适用：${item.rolesLabel}',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.3),
                ),
                const SizedBox(height: 1),
                Text(
                  '需要：$reqText',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: canUse ? cs.onSurfaceVariant : cs.error,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          _buildAction(context, item, currentRole, canUse),
        ],
      ),
    );
  }

  Widget _buildAction(BuildContext context, FeatureCatalogItem item, String currentRole, bool canUse) {
    final cs = Theme.of(context).colorScheme;
    if (item.comingSoon) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text('即将上线', style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
      );
    }
    if (!canUse) {
      final target = item.targetRole;
      return OutlinedButton(
        key: ValueKey('feature_map_enable_${item.key}'),
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          minimumSize: const Size(0, 34),
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        onPressed: () => _switchScene(target),
        child: Text('切换到${featureRoleLabel(target)}模式'),
      );
    }
    if (item.requiresMetrics && !widget.state.enableMetricsTracking) {
      return OutlinedButton(
        key: ValueKey('feature_map_enable_${item.key}'),
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          minimumSize: const Size(0, 34),
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        onPressed: _enableMetrics,
        child: const Text('开启健康数据'),
      );
    }
    if (item.requiresKitchen && !_kitchenFlag.enabled) {
      return OutlinedButton(
        key: ValueKey('feature_map_enable_${item.key}'),
        style: OutlinedButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          minimumSize: const Size(0, 34),
          textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        onPressed: _enableKitchen,
        child: const Text('开启厨房显示'),
      );
    }
    if (item.key == 'feature_map') {
      return Container(
        key: ValueKey('feature_map_current_${item.key}'),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          '当前页',
          style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
        ),
      );
    }
    return FilledButton.tonal(
      key: ValueKey('feature_map_open_${item.key}'),
      style: FilledButton.styleFrom(
        visualDensity: VisualDensity.compact,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        minimumSize: const Size(0, 34),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
      onPressed: () {
        final opened = openFeatureCatalogItem(
          context,
          state: widget.state,
          featureKey: item.key,
          kitchenFlag: _kitchenFlag,
        );
        if (!opened) {
          _snack('当前页暂无法打开「${item.label}」');
        }
      },
      child: const Text('打开'),
    );
  }
}
