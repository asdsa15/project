// v2.0 全局一搜直达（App 端）+ §10.2 S1/S5 联网来源卡与来源管理入口。
//
// 顶部搜索框（自动聚焦、300ms 防抖、清除、提交即搜）+ 范围切换（记录 / 联网）+
// 记录模式：类型筛选 chips + 结果列表（类型徽标 / 标题 / snippet / 日期），点击按
// 服务端 `target` 跳转到现有页面；联网模式：时间/域名策略/正文提取 + 来源卡
// （来源编号、类别、核实状态、交叉验证、仅摘要提示、降级说明、如何核实指引）。
// 联网搜索失败或超时不影响本地记录搜索，可随时切回「记录」。
//
// 接线：由 `AppDrawer.onGlobalSearch` 打开：
//   Navigator.push(context, MaterialPageRoute(builder: (_) => GlobalSearchPage(state: state)));

import 'dart:async';

// 与项目其余页面保持一致使用 flutter/material；Flutter 3.50 的迁移提示不影响构建。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'fixed_costs_page.dart';
import 'personal_extras_page.dart';
import 'reconcile_page.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/api_client.dart' show ApiException;
import '../services/app_state.dart';
import '../services/search_service.dart';
import '../theme/tokens.dart';
import '../widgets/common/common.dart';
import 'action_page.dart';
import 'assets_depreciation_page.dart';
import 'family_chat_page.dart';
import 'family_hub_page.dart';
import 'homework_page.dart';
import 'kitchen_page.dart';
import 'pantry_insights_page.dart';
import 'settings/sources_management_page.dart';
import 'travel_page.dart';
import 'wishlist_page.dart';

/// 防抖等待时长：连续输入 300ms 后才发起一次请求。
const Duration kGlobalSearchDebounce = Duration(milliseconds: 300);

enum _SearchScope { local, web }

class GlobalSearchPage extends StatefulWidget {
  const GlobalSearchPage({
    super.key,
    required this.state,
    this.initialQuery,
    this.service,
  });

  final AppState state;

  /// 可选初始关键词（例如从其他页面带入）；非空时进入页面即搜索一次。
  final String? initialQuery;

  /// 仅测试 / 复用注入；为空时由 `state.client` 的 baseUrl / apiKey 构造。
  final SearchService? service;

  @override
  State<GlobalSearchPage> createState() => _GlobalSearchPageState();
}

class _GlobalSearchPageState extends State<GlobalSearchPage> {
  late final SearchService _service;
  late final TextEditingController _controller;
  final FocusNode _focusNode = FocusNode();
  final TextEditingController _domainAllowCtrl = TextEditingController();
  final TextEditingController _domainDenyCtrl = TextEditingController();

  Timer? _debounce;
  String? _selectedType;
  List<SearchAvailableType> _availableTypes = kSearchFallbackTypes;
  List<SearchItem> _items = const <SearchItem>[];
  SearchResult? _lastResult;
  int _total = 0;
  bool _loading = false;
  String? _error;
  String _activeQuery = '';
  bool _hasSearched = false;
  int _requestSeq = 0;
  _SearchScope _scope = _SearchScope.local;
  String? _webTimeRange;
  bool _webExtract = true;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? SearchService.fromState(widget.state);
    final initial = (widget.initialQuery ?? '').trim();
    _controller = TextEditingController(text: initial);
    if (initial.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _runSearch(initial);
      });
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _domainAllowCtrl.dispose();
    _domainDenyCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  // ----- 搜索调度 -----

  void _clearResults() {
    _loading = false;
    _error = null;
    _items = const <SearchItem>[];
    _lastResult = null;
    _total = 0;
    _activeQuery = '';
    _hasSearched = false;
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    final q = value.trim();
    if (q.isEmpty) {
      _requestSeq++;
      setState(_clearResults);
      return;
    }
    setState(() {}); // 刷新清除按钮
    _debounce = Timer(kGlobalSearchDebounce, () {
      if (mounted) _runSearch(q);
    });
  }

  void _onSubmitted(String value) {
    _debounce?.cancel();
    final q = value.trim();
    if (q.isEmpty) {
      _resetToGuide();
      return;
    }
    _runSearch(q);
  }

  void _resetToGuide() {
    _debounce?.cancel();
    _requestSeq++;
    setState(_clearResults);
  }

  Future<void> _runSearch(String rawQuery) async {
    final q = rawQuery.trim();
    if (q.isEmpty) return;
    _debounce?.cancel();
    final seq = ++_requestSeq;
    final scope = _scope;
    setState(() {
      _loading = true;
      _error = null;
      _activeQuery = q;
      _hasSearched = true;
    });
    try {
      final SearchResult result;
      if (scope == _SearchScope.web) {
        final allow = _domainAllowCtrl.text.trim();
        final deny = _domainDenyCtrl.text.trim();
        result = await _service.searchWeb(
          query: q,
          timeRange: _webTimeRange,
          domainAllow: allow.isEmpty ? null : <String>[allow],
          domainDeny: deny.isEmpty ? null : <String>[deny],
          extract: _webExtract,
        );
      } else {
        result = await _service.search(
          query: q,
          types: _selectedType == null ? null : <String>[_selectedType!],
        );
      }
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _error = null;
        _items = result.items;
        _lastResult = result;
        _total = result.total < result.items.length
            ? result.items.length
            : result.total;
        if (scope == _SearchScope.local && result.availableTypes.isNotEmpty) {
          _availableTypes = result.availableTypes;
          if (_selectedType != null &&
              !_availableTypes.any((t) => t.type == _selectedType)) {
            _selectedType = null;
          }
        }
      });
    } on ApiException catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _error = e.message.isEmpty ? '搜索失败，请稍后重试' : e.message;
      });
    } catch (_) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _loading = false;
        _error = '搜索失败，请稍后重试';
      });
    }
  }

  void _onRetry() {
    final q = _controller.text.trim();
    _runSearch(q.isEmpty ? _activeQuery : q);
  }

  void _selectType(String? type) {
    if (_selectedType == type) return;
    setState(() => _selectedType = type);
    _debounce?.cancel();
    final q = _controller.text.trim();
    if (q.isNotEmpty) _runSearch(q);
  }

  void _selectScope(_SearchScope scope) {
    if (_scope == scope) return;
    _debounce?.cancel();
    setState(() {
      _scope = scope;
      _loading = false;
      _error = null;
      _items = const <SearchItem>[];
      _lastResult = null;
      _total = 0;
    });
    final q = _controller.text.trim();
    if (q.isNotEmpty) _runSearch(q);
  }

  void _selectWebTimeRange(String? range) {
    if (_webTimeRange == range) return;
    setState(() => _webTimeRange = range);
    final q = _controller.text.trim();
    if (q.isNotEmpty && _scope == _SearchScope.web) {
      _debounce?.cancel();
      _runSearch(q);
    }
  }

  void _setWebExtract(bool value) {
    if (_webExtract == value) return;
    setState(() => _webExtract = value);
    final q = _controller.text.trim();
    if (q.isNotEmpty && _scope == _SearchScope.web) {
      _debounce?.cancel();
      _runSearch(q);
    }
  }

  void _applyFilters() {
    final q = _controller.text.trim();
    if (q.isEmpty) return;
    _debounce?.cancel();
    _runSearch(q);
  }

  void _clearQuery() {
    _debounce?.cancel();
    _requestSeq++;
    _controller.clear();
    setState(_clearResults);
    _focusNode.requestFocus();
  }

  void _openSourcesManagement() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SourcesManagementPage(state: widget.state),
      ),
    );
  }

  // ----- 结果点击 → 现有页面 / 外部链接 -----

  void _showUnavailableHint(SearchItem item) {
    final hint = item.target == 'transactions'
        ? '请前往「行动」页切换到「私人记账」查看'
        : '请从对应模块查看';
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(content: Text('${item.entityTypeLabel} · ${item.title}（$hint）')),
    );
  }

  Future<void> _openWebItem(SearchItem item) async {
    final raw = (item.url ?? '').trim();
    final uri = Uri.tryParse(raw);
    var opened = false;
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      try {
        opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {
        opened = false;
      }
    }
    if (opened || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(content: Text('无法直接打开链接：$raw')),
    );
  }

  void _openItem(SearchItem item) {
    FocusScope.of(context).unfocus();
    final Widget? page = switch (item.target) {
      'trips' => TravelPage(state: widget.state),
      // 大件资产（assets）与其票据（asset_documents）都归口「大件资产折旧」页；
      // 票据明细页若后续落地（AssetMaintenancePage 等），在此替换即可。
      'assets' || 'asset_documents' => AssetsDepreciationPage(
        state: widget.state,
      ),
      'recipes' => KitchenPage(state: widget.state),
      'pantry' => PantryInsightsPage(state: widget.state),
      // 家庭共享购物清单在家庭协作中心「购物」页签（默认 tab 0）；
      // 心愿与追价统一入口是 WishlistPage（price_alerts / price_records）。
      'shopping' => FamilyHubPage(state: widget.state),
      'homework' => HomeworkPage(state: widget.state),
      // v1.8.1：家庭聊天消息 → 进入后定位并高亮该条。
      'family_chat' => FamilyChatPage(
        state: widget.state,
        initialMessageId: item.entityId,
      ),
      // v1.8.1：待办 → ActionPage 待办 tab 并高亮；私人账单 → 记账 tab 并高亮。
      'todos' => ActionPage(
        state: widget.state,
        initialTab: 0,
        highlightId: item.entityId,
      ),
      'transactions' => ActionPage(
        state: widget.state,
        initialTab: 1,
        highlightId: item.entityId,
      ),
      'price_alerts' || 'price_records' => const WishlistPage(),
      _ => null,
    };
    if (page == null) {
      _showUnavailableHint(item);
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  // ----- 视图 -----

  Widget _buildTypeChips(ThemeData theme) {
    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: kGapPage, vertical: 4),
        children: <Widget>[
          _typeChip(
            key: const ValueKey('global-search-chip-all'),
            label: '全部',
            selected: _selectedType == null,
            onTap: () => _selectType(null),
          ),
          for (final t in _availableTypes)
            _typeChip(
              key: ValueKey('global-search-chip-${t.type}'),
              label: t.label,
              selected: _selectedType == t.type,
              onTap: () => _selectType(t.type),
            ),
        ],
      ),
    );
  }

  Widget _typeChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(right: kGapItem),
      child: ChoiceChip(
        key: key,
        label: Text(label),
        selected: selected,
        onSelected: (_) => onTap(),
        visualDensity: VisualDensity.compact,
        showCheckmark: false,
      ),
    );
  }

  Widget _buildScopeRow(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kGapPage, 0, kGapPage, 2),
      child: Row(
        children: <Widget>[
          ChoiceChip(
            key: const ValueKey('global-search-scope-local'),
            label: const Text('记录'),
            selected: _scope == _SearchScope.local,
            onSelected: (_) => _selectScope(_SearchScope.local),
            visualDensity: VisualDensity.compact,
            showCheckmark: false,
          ),
          const SizedBox(width: kGapItem),
          ChoiceChip(
            key: const ValueKey('global-search-scope-web'),
            label: const Text('联网'),
            selected: _scope == _SearchScope.web,
            onSelected: (_) => _selectScope(_SearchScope.web),
            visualDensity: VisualDensity.compact,
            showCheckmark: false,
          ),
          const Spacer(),
          Text(
            _scope == _SearchScope.web ? '来源卡 · 核实状态 · 时间/域名策略' : '家庭共享 + 个人记录',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWebFilters(ThemeData theme) {
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(kGapPage, 2, kGapPage, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: <Widget>[
                _typeChip(
                  key: const ValueKey('global-search-time-any'),
                  label: '不限时间',
                  selected: _webTimeRange == null,
                  onTap: () => _selectWebTimeRange(null),
                ),
                for (final e in kSearchTimeRangeLabels.entries)
                  _typeChip(
                    key: ValueKey('global-search-time-${e.key}'),
                    label: e.value,
                    selected: _webTimeRange == e.key,
                    onTap: () => _selectWebTimeRange(e.key),
                  ),
              ],
            ),
          ),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey('global-search-domain-allow'),
                  controller: _domainAllowCtrl,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _applyFilters(),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: '仅这些域名（如 gov.cn）',
                  ),
                ),
              ),
              const SizedBox(width: kGapItem),
              Expanded(
                child: TextField(
                  key: const ValueKey('global-search-domain-deny'),
                  controller: _domainDenyCtrl,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _applyFilters(),
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: '排除域名（如 广告站）',
                  ),
                ),
              ),
            ],
          ),
          Row(
            children: <Widget>[
              FilterChip(
                key: const ValueKey('global-search-extract-toggle'),
                label: const Text('尝试抓取正文'),
                selected: _webExtract,
                onSelected: _setWebExtract,
                visualDensity: VisualDensity.compact,
              ),
              const Spacer(),
              TextButton(
                key: const ValueKey('global-search-apply-filters'),
                onPressed: _applyFilters,
                child: Text(
                  '应用筛选',
                  style: TextStyle(
                    color: _controller.text.trim().isEmpty
                        ? cs.onSurfaceVariant
                        : cs.primary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMessageCard({
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? action,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(kGapPage, 32, kGapPage, kGapPage),
      children: <Widget>[
        AppCard(
          key: key,
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 44, color: cs.primary),
              const SizedBox(height: 12),
              Text(
                title,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              if (action != null) ...<Widget>[
                const SizedBox(height: 16),
                action,
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildGuide() {
    return _buildMessageCard(
      key: const ValueKey('global-search-guide'),
      icon: Icons.manage_search_rounded,
      title: '一搜直达',
      subtitle: '输入关键词，搜索你有权查看的家庭共享与个人记录：账单、待办、行程、资产、菜谱、作业、家庭消息等。',
    );
  }

  Widget _buildLoading() {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        key: const ValueKey('global-search-loading'),
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          CircularProgressIndicator(strokeWidth: 2.6, color: cs.primary),
          const SizedBox(height: 12),
          Text(
            _scope == _SearchScope.web ? '正在联网搜索…' : '正在搜索…',
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildError(String message) {
    final webHint = _scope == _SearchScope.web
        ? '\n联网搜索失败不影响本地记录搜索，可切回「记录」继续搜索。'
        : '';
    return _buildMessageCard(
      key: const ValueKey('global-search-error'),
      icon: Icons.cloud_off_rounded,
      title: '搜索失败',
      subtitle: '$message$webHint',
      action: FilledButton.icon(
        key: const ValueKey('global-search-retry'),
        onPressed: _onRetry,
        icon: const Icon(Icons.refresh),
        label: const Text('重试'),
      ),
    );
  }

  Widget _buildEmpty() {
    return _buildMessageCard(
      key: const ValueKey('global-search-empty'),
      icon: Icons.search_off_rounded,
      title: '没有找到相关记录',
      subtitle: '仅搜索你有权查看的家庭共享与个人记录，换个关键词或筛选其他类型试试。',
    );
  }

  Widget _buildWebEmpty() {
    return _buildMessageCard(
      key: const ValueKey('global-search-web-empty'),
      icon: Icons.travel_explore_rounded,
      title: '没有找到相关网页结果',
      subtitle: '可以换个关键词，或放宽时间范围、去掉域名限制后重试；本地记录仍可在「记录」中搜索。',
    );
  }

  Widget _buildResultItem(SearchItem item) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final title = item.title.isEmpty ? '（无标题）' : item.title;
    return AppCard(
      key: ValueKey('global-search-item-${item.entityType}-${item.entityId}'),
      onTap: () => _openItem(item),
      padding: const EdgeInsets.all(kPadCard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: cs.primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    item.entityTypeLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              if (item.date.isNotEmpty) ...<Widget>[
                const SizedBox(width: kGapItem),
                Text(
                  item.date,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              const Spacer(),
              Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          if (item.snippet.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              item.snippet,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildResults() {
    final theme = Theme.of(context);
    return ListView.builder(
      key: const ValueKey('global-search-results'),
      padding: const EdgeInsets.fromLTRB(kGapPage, 4, kGapPage, kGapPage),
      itemCount: _items.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: kGapItem),
            child: Text(
              '找到 $_total 条记录',
              key: const ValueKey('global-search-summary'),
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          );
        }
        return _buildResultItem(_items[index - 1]);
      },
    );
  }

  // ----- 联网来源卡视图 -----

  Color _verificationColor(String? status) {
    final cs = Theme.of(context).colorScheme;
    switch ((status ?? '').trim()) {
      case 'verified':
        return cs.primary;
      case 'estimated':
        return cs.tertiary;
      case 'stale':
        return cs.error;
      case 'unverified':
      default:
        return cs.onSurfaceVariant;
    }
  }

  Widget _badge({
    required String label,
    Color? color,
    Key? key,
  }) {
    final cs = Theme.of(context).colorScheme;
    final c = color ?? cs.onSurfaceVariant;
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: c.withValues(alpha: 0.35), width: 0.6),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: c,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _buildWebNotice({
    required String text,
    required IconData icon,
    Color? color,
    Key? key,
  }) {
    final cs = Theme.of(context).colorScheme;
    final c = color ?? cs.tertiary;
    return Container(
      key: key,
      margin: const EdgeInsets.only(bottom: kGapItem),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: c.withValues(alpha: 0.35), width: 0.6),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: c),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: cs.onSurface,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGuidanceCard(SearchGuidance guidance) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return AppCard(
      key: const ValueKey('global-search-guidance'),
      padding: const EdgeInsets.all(kPadCard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.fact_check_outlined, size: 18, color: cs.tertiary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '缺少可靠证据 · 如何核实',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (guidance.note.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              guidance.note,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
          if (guidance.categories.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '涉及领域：${guidance.categories.map(_sensitiveDomainLabel).join(' / ')}',
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          for (final step in guidance.howToVerify) ...<Widget>[
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('· '),
                Expanded(
                  child: Text(
                    step,
                    style: theme.textTheme.bodySmall?.copyWith(height: 1.45),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String _sensitiveDomainLabel(String domain) {
    switch (domain) {
      case 'finance':
        return '资金/理财';
      case 'medical':
        return '医疗/用药';
      case 'legal':
        return '法律';
      case 'policy':
        return '政策法规';
      default:
        return domain;
    }
  }

  Widget _buildWebResultItem(SearchItem item, int position) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final index = item.index ?? position + 1;
    final title = item.title.isEmpty ? '（无标题）' : item.title;
    final verColor = _verificationColor(item.verificationStatus);
    final metaParts = <String>[
      if ((item.source ?? '').isNotEmpty) item.source!,
      if ((item.domain ?? '').isNotEmpty && item.domain != item.source)
        item.domain!,
      if ((item.publishedAt ?? '').isNotEmpty) item.publishedAt!,
    ];
    return AppCard(
      key: ValueKey('global-search-web-item-$index'),
      onTap: item.isWebResult ? () => _openWebItem(item) : null,
      padding: const EdgeInsets.all(kPadCard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _badge(
                key: ValueKey('global-search-web-index-$index'),
                label: '来源 $index',
                color: cs.primary,
              ),
              _badge(
                label: searchSourceCategoryLabel(item.category),
                color: cs.secondary,
              ),
              _badge(
                key: ValueKey('global-search-web-verification-$index'),
                label: searchVerificationLabel(item.verificationStatus),
                color: verColor,
              ),
              if (item.crossVerified)
                _badge(
                  key: ValueKey('global-search-web-cross-$index'),
                  label: '交叉验证',
                  color: cs.primary,
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            title,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          if (metaParts.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              metaParts.join(' · '),
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          if (item.summaryOnly) ...<Widget>[
            const SizedBox(height: 6),
            _badge(
              key: ValueKey('global-search-web-summary-only-$index'),
              label: '正文抓取失败，仅有摘要',
              color: cs.tertiary,
            ),
          ],
          if (item.snippet.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              item.snippet,
              maxLines: item.summaryOnly ? 3 : 5,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ],
          if ((item.verificationNote ?? '').isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              item.verificationNote!,
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          if (item.isWebResult) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Icon(Icons.link_rounded, size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    item.url!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Icon(
                  Icons.open_in_new_rounded,
                  size: 14,
                  color: cs.onSurfaceVariant,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildWebResults(SearchResult result) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final children = <Widget>[
      Padding(
        padding: const EdgeInsets.only(bottom: kGapItem),
        child: Text(
          '找到 ${_total < result.items.length ? result.items.length : _total} 条网页来源',
          key: const ValueKey('global-search-summary'),
          style: theme.textTheme.labelMedium?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      ),
    ];
    if (result.providers.isNotEmpty) {
      final providerText = result.providers
          .map((p) {
            final name = p.provider.isEmpty ? 'unknown' : p.provider;
            if (!p.ok) {
              return '$name（失败${p.error != null ? '：${p.error}' : ''}）';
            }
            return '$name（${p.count} 条 · ${p.elapsedMs} ms${p.degraded ? ' · 降级' : ''}）';
          })
          .join(' · ');
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: kGapItem),
          child: Text(
            '搜索提供方：$providerText',
            key: const ValueKey('global-search-providers'),
            style: theme.textTheme.labelSmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        ),
      );
    }
    if (result.degraded) {
      children.add(
        _buildWebNotice(
          key: const ValueKey('global-search-degraded-notice'),
          icon: Icons.swap_horiz_rounded,
          color: cs.tertiary,
          text: 'SearXNG 未生效或失败，已回退原搜索引擎，结果可能不完整（降级）。',
        ),
      );
    }
    if (result.hasSummaryOnly) {
      final extra = result.extraction?.note.trim() ?? '';
      children.add(
        _buildWebNotice(
          key: const ValueKey('global-search-summary-only-notice'),
          icon: Icons.article_outlined,
          color: cs.tertiary,
          text: extra.isEmpty
              ? '正文抓取失败，仅有摘要'
              : '正文抓取失败，仅有摘要（$extra）',
        ),
      );
    }
    final seenNotes = <String>{};
    for (final note in result.notes) {
      if (note.trim().isEmpty) continue;
      if (note.contains('正文提取失败') || note.contains('仅返回搜索摘要')) {
        continue; // 已由 summary_only 提示覆盖
      }
      if (!seenNotes.add(note)) continue;
      children.add(
        _buildWebNotice(
          key: ValueKey('global-search-note-${seenNotes.length}'),
          icon: Icons.info_outline_rounded,
          color: cs.onSurfaceVariant,
          text: note,
        ),
      );
    }
    final guidance = result.guidance;
    if (guidance != null &&
        (guidance.missingReliableEvidence || guidance.howToVerify.isNotEmpty)) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: kGapItem),
          child: _buildGuidanceCard(guidance),
        ),
      );
    }
    for (var i = 0; i < result.items.length; i++) {
      children.add(_buildWebResultItem(result.items[i], i));
    }
    return SingleChildScrollView(
      key: const ValueKey('global-search-web-results'),
      padding: const EdgeInsets.fromLTRB(kGapPage, 4, kGapPage, kGapPage),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _directLinks(){
    final q=_controller.text.trim();
    final entries=<(String,String,WidgetBuilder)>[
      ('转账找不到 还款到账 通知 自动记账 漏记 核对','待核对',(_)=>ReconcilePage(state:widget.state)),
      ('取件码 驿站 代取 快递 包裹','快递',(_)=>PersonalExtrasPage(state:widget.state,initialTab:2)),
      ('还卡 信用卡 资金 还款 固定支出 房租','固定收支',(_)=>FixedCostsPage(state:widget.state)),
    ];
    return Wrap(spacing:6,children:[for(final e in entries)
      if(q.isEmpty||e.$1.split(' ').any((word)=>word.contains(q)||q.contains(word)))
        ActionChip(label:Text(e.$2),onPressed:()=>Navigator.push(context,MaterialPageRoute<void>(builder:e.$3)))]);
  }
  Widget _buildBody() {
    final inputEmpty = _controller.text.trim().isEmpty;
    if (inputEmpty && !_hasSearched) return _buildGuide();
    if (_loading) return _buildLoading();
    if (_error != null) return _buildError(_error!);
    if (_items.isEmpty) {
      return _scope == _SearchScope.web ? _buildWebEmpty() : _buildEmpty();
    }
    if (_scope == _SearchScope.web) {
      final result =
          _lastResult ??
          SearchResult(
            query: _activeQuery,
            total: _total,
            items: _items,
            availableTypes: const <SearchAvailableType>[],
          );
      return _buildWebResults(result);
    }
    return _buildResults();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('全局搜索'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('global-search-sources-action'),
            tooltip: '来源管理',
            icon: const Icon(Icons.hub_outlined),
            onPressed: _openSourcesManagement,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(
                kGapPage,
                kGapItem,
                kGapPage,
                kGapItem / 2,
              ),
              child: TextField(
                key: const ValueKey('global-search-input'),
                controller: _controller,
                focusNode: _focusNode,
                autofocus: true,
                textInputAction: TextInputAction.search,
                onChanged: _onChanged,
                onSubmitted: _onSubmitted,
                decoration: InputDecoration(
                  hintText: _scope == _SearchScope.web
                      ? '联网搜索新闻、政策、资讯与来源…'
                      : '搜索账目、待办、行程、资产、菜谱…',
                  prefixIcon: Icon(
                    _scope == _SearchScope.web ? Icons.public : Icons.search,
                  ),
                  suffixIcon: _controller.text.isEmpty
                      ? null
                      : IconButton(
                          key: const ValueKey('global-search-clear'),
                          tooltip: '清除',
                          icon: const Icon(Icons.close),
                          onPressed: _clearQuery,
                        ),
                ),
              ),
            ),
            _buildScopeRow(theme),
            if (_scope == _SearchScope.local)
              _buildTypeChips(theme)
            else
              _buildWebFilters(theme),
            if(_scope==_SearchScope.local&&(_controller.text.isNotEmpty||MediaQuery.viewInsetsOf(context).bottom==0))_directLinks(),
            Expanded(child: _buildBody()),
          ],
        ),
      ),
    );
  }
}
