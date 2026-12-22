// LifeOS v1.6 批次 0.8 · 记账轻量规则页（方案 §3.12）。
//
// - 只依赖 [TxnRulesApi]（默认 [TxnRulesService.instance]，测试注入假实现，不连真实网络）；
// - 单条件规则：文本包含关键词即命中（服务端做 NFKC + 小写 + 折叠空白），不做布尔组合/正则；
// - 每个 owner 最多 20 条（含停用）；达到上限后「新增规则」禁用并解释原因；
// - 「立即应用到未分类交易」先 dry-run 预览命中数与样例，再用底部面板（非 AlertDialog）确认写入；
// - 新增/编辑/删除确认都走 showModalBottomSheet；表单随键盘上移、内部可滚动；
// - 全程 ListView / Wrap 自适应，320dp 窄屏可滚动、不溢出。

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/txn_rules_service.dart';
import '../theme/tokens.dart';

/// 把任意异常转成可读中文提示。
String readableTxnRuleError(Object error) {
  if (error is TxnRuleApiException) return error.message;
  final text = error.toString();
  return text.startsWith('Exception: ') ? text.substring('Exception: '.length) : text;
}

class TxnRulesPage extends StatefulWidget {
  const TxnRulesPage({super.key, this.service});

  /// 注入的接口实现；为空时使用 [TxnRulesService.instance]。
  final TxnRulesApi? service;

  @override
  State<TxnRulesPage> createState() => _TxnRulesPageState();
}

class _TxnRulesPageState extends State<TxnRulesPage> {
  late final TxnRulesApi _api = widget.service ?? TxnRulesService.instance;

  bool _loading = true;
  String? _error;
  List<TxnRule> _rules = const <TxnRule>[];
  int _limit = kTxnRuleLimit;
  bool _applying = false;
  final Set<String> _toggling = <String>{};

  bool get _atLimit => _rules.length >= _limit;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool showSpinner = true}) async {
    if (mounted) {
      setState(() {
        if (showSpinner) _loading = true;
        _error = null;
      });
    }
    try {
      final res = await _api.list();
      if (!mounted) return;
      setState(() {
        _rules = res.rules;
        _limit = res.limit > 0 ? res.limit : kTxnRuleLimit;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = readableTxnRuleError(e);
      });
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _toggle(TxnRule rule, bool value) async {
    if (_toggling.contains(rule.id)) return;
    setState(() => _toggling.add(rule.id));
    try {
      final updated = await _api.setEnabled(rule.id, value);
      if (!mounted) return;
      setState(() {
        _rules = _rules.map((r) => r.id == updated.id ? updated : r).toList(growable: false);
      });
      _snack(updated.enabled ? '已启用规则「${updated.keyword}」' : '已停用规则「${updated.keyword}」');
    } catch (e) {
      if (!mounted) return;
      _snack('切换失败：${readableTxnRuleError(e)}');
    } finally {
      if (mounted) setState(() => _toggling.remove(rule.id));
    }
  }

  Future<void> _openForm({TxnRule? existing}) async {
    if (existing == null && _atLimit) {
      _snack('已达到 $_limit 条上限（含停用规则），请先删除一条不用的规则');
      return;
    }
    final saved = await showModalBottomSheet<TxnRule>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (_) => _TxnRuleFormSheet(api: _api, existing: existing),
    );
    if (saved == null || !mounted) return;
    _snack(existing == null ? '已新增规则「${saved.keyword}」' : '已更新规则「${saved.keyword}」');
    await _load(showSpinner: false);
  }

  Future<void> _delete(TxnRule rule) async {
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (_) => _DeleteRuleSheet(rule: rule),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _api.delete(rule.id);
      if (!mounted) return;
      _snack('已删除规则「${rule.keyword}」，空出的名额可以再新增规则');
      await _load(showSpinner: false);
    } catch (e) {
      if (mounted) _snack('删除失败：${readableTxnRuleError(e)}');
    }
  }

  Future<void> _applyFlow() async {
    if (_applying) return;
    setState(() => _applying = true);
    TxnRuleApplyResult preview;
    try {
      preview = await _api.previewApply();
    } catch (e) {
      if (mounted) {
        setState(() => _applying = false);
        _snack('预览失败：${readableTxnRuleError(e)}');
      }
      return;
    }
    if (!mounted) return;
    setState(() => _applying = false);
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (_) => _ApplyPreviewSheet(preview: preview),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _applying = true);
    try {
      final res = await _api.apply();
      if (!mounted) return;
      _snack(res.applied > 0 ? '已为 ${res.applied} 条未分类交易补充分类' : '没有需要补充分类的交易');
      await _load(showSpinner: false);
    } catch (e) {
      if (mounted) _snack('应用失败：${readableTxnRuleError(e)}');
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('记账分类规则'),
        actions: <Widget>[
          IconButton(
            tooltip: '刷新',
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : () => _load(),
          ),
        ],
      ),
      body: SafeArea(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(kGapPage),
        children: <Widget>[
          const SizedBox(height: 56),
          Icon(Icons.cloud_off_outlined, size: 48, color: theme.colorScheme.outline),
          const SizedBox(height: 12),
          Text('规则加载失败', textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(_error!, textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
          const SizedBox(height: 16),
          Center(
            child: OutlinedButton.icon(
              key: const ValueKey<String>('txn-rules-retry'),
              onPressed: () => _load(),
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ),
        ],
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(showSpinner: false),
      child: ListView(
        key: const ValueKey<String>('txn-rules-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(kGapPage),
        children: <Widget>[
          _buildHeaderCard(context),
          const SizedBox(height: kGapCard),
          _buildApplyCard(context),
          const SizedBox(height: kGapCard),
          if (_rules.isEmpty) _buildEmptyCard(context) else ..._rules.map((r) => _buildRuleCard(context, r)),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _buildHeaderCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '已用 ${_rules.length} / $_limit 条',
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                if (_atLimit)
                  Text('已达上限', style: theme.textTheme.labelMedium?.copyWith(color: kWarning, fontWeight: FontWeight.w700)),
              ],
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                minHeight: 6,
                value: _limit > 0 ? (_rules.length / _limit).clamp(0.0, 1.0).toDouble() : 0,
                color: _atLimit ? kWarning : theme.colorScheme.primary,
                backgroundColor: theme.colorScheme.surfaceContainerHighest,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _atLimit
                  ? '已达到 $_limit 条上限（含停用规则），新增按钮已禁用；删除一条不用的规则后即可继续添加。'
                  : '每条交易只取优先级最高（数字最大、同优先级先创建的优先）的启用规则，命中的第一条生效；最多保存 $_limit 条（含停用规则）。',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey<String>('txn-rules-add'),
                onPressed: _atLimit ? null : () => _openForm(),
                icon: const Icon(Icons.add),
                label: Text(_atLimit ? '已达上限 $_limit 条，无法新增' : '新增规则'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildApplyCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('应用到未分类交易', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              '只给「支付」类型且分类为空的本人交易补分类，不覆盖已分类、不触碰已删交易。先预览命中数量与样例，确认后才会写入。',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                key: const ValueKey<String>('txn-rules-apply'),
                onPressed: _applying ? null : _applyFlow,
                icon: _applying
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.auto_fix_high_outlined),
                label: Text(_applying ? '正在处理…' : '立即应用到未分类交易'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyCard(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
        child: Column(
          children: <Widget>[
            Icon(Icons.rule_folder_outlined, size: 48, color: theme.colorScheme.outline),
            const SizedBox(height: 10),
            Text('还没有分类规则', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              '例如：关键词「星巴克」→ 分类「餐饮·咖啡」。新记账、同步和导入的交易在分类为空时会自动套用；历史未分类交易可用上方「立即应用到未分类交易」补全。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }

  Widget _tag(BuildContext context, String text) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(text, style: theme.textTheme.labelSmall),
    );
  }

  Widget _buildRuleCard(BuildContext context, TxnRule rule) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final busy = _toggling.contains(rule.id);
    final name = rule.name;
    return Card(
      key: ValueKey<String>('txn-rule-card-${rule.id}'),
      margin: const EdgeInsets.only(bottom: kGapCard),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (name != null && name.isNotEmpty)
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                          ),
                        Text(
                          '「${rule.keyword}」',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '→ ${rule.category}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ],
                    ),
                  ),
                ),
                IconButton(
                  key: ValueKey<String>('txn-rule-edit-${rule.id}'),
                  tooltip: '编辑',
                  icon: const Icon(Icons.edit_outlined),
                  onPressed: busy ? null : () => _openForm(existing: rule),
                ),
                IconButton(
                  key: ValueKey<String>('txn-rule-delete-${rule.id}'),
                  tooltip: '删除',
                  icon: const Icon(Icons.delete_outline),
                  color: kDanger,
                  onPressed: busy ? null : () => _delete(rule),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  _tag(context, '字段：${kTxnRuleMatchFieldLabels[rule.matchField] ?? rule.matchField}'),
                  _tag(context, '优先级 ${rule.priority}'),
                  _tag(context, '命中 ${rule.hitCount} 次'),
                ],
              ),
            ),
            const SizedBox(height: 2),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    rule.enabled ? '已启用：新交易与该按钮都会套用' : '已停用：不参与任何自动分类',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: rule.enabled ? kSuccess : scheme.outline),
                  ),
                ),
                if (busy)
                  const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                Switch(
                  key: ValueKey<String>('txn-rule-switch-${rule.id}'),
                  value: rule.enabled,
                  onChanged: busy ? null : (v) => _toggle(rule, v),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新增 / 编辑表单（底部面板，随键盘上移、内部可滚动）
// ---------------------------------------------------------------------------
class _TxnRuleFormSheet extends StatefulWidget {
  const _TxnRuleFormSheet({required this.api, this.existing});

  final TxnRulesApi api;
  final TxnRule? existing;

  @override
  State<_TxnRuleFormSheet> createState() => _TxnRuleFormSheetState();
}

class _TxnRuleFormSheetState extends State<_TxnRuleFormSheet> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _keyword;
  late final TextEditingController _category;
  late final TextEditingController _name;
  late final TextEditingController _priority;
  late String _matchField;
  late bool _enabled;
  bool _saving = false;
  String? _error;

  bool get _editing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _keyword = TextEditingController(text: e?.keyword ?? '');
    _category = TextEditingController(text: e?.category ?? '');
    _name = TextEditingController(text: e?.name ?? '');
    _priority = TextEditingController(text: '${e?.priority ?? kTxnRulePriorityDefault}');
    _matchField = kTxnRuleMatchFields.contains(e?.matchField) ? e!.matchField : 'merchant';
    _enabled = e?.enabled ?? true;
  }

  @override
  void dispose() {
    _keyword.dispose();
    _category.dispose();
    _name.dispose();
    _priority.dispose();
    super.dispose();
  }

  String? _validateKeyword(String? v) {
    final t = (v ?? '').trim();
    if (t.isEmpty) return '请填写关键词（不能只有空白）';
    if (t.runes.length > kTxnRuleKeywordMax) return '关键词不能超过 $kTxnRuleKeywordMax 个字符（当前 ${t.runes.length} 个）';
    return null;
  }

  String? _validateCategory(String? v) {
    final t = (v ?? '').trim();
    if (t.isEmpty) return '请填写分类名称（不能只有空白）';
    if (t.runes.length > kTxnRuleCategoryMax) return '分类不能超过 $kTxnRuleCategoryMax 个字符（当前 ${t.runes.length} 个）';
    return null;
  }

  String? _validateName(String? v) {
    final t = (v ?? '').trim();
    if (t.runes.length > kTxnRuleNameMax) return '规则名称不能超过 $kTxnRuleNameMax 个字符';
    return null;
  }

  String? _validatePriority(String? v) {
    final t = (v ?? '').trim();
    if (t.isEmpty) return '请填写优先级（0–$kTxnRulePriorityMax 的整数）';
    final n = int.tryParse(t);
    if (n == null) return '优先级必须是整数';
    if (n < kTxnRulePriorityMin || n > kTxnRulePriorityMax) return '优先级需在 $kTxnRulePriorityMin–$kTxnRulePriorityMax 之间';
    return null;
  }

  Future<void> _submit() async {
    final form = _formKey.currentState;
    if (form == null || !form.validate()) return;
    final draft = TxnRuleDraft(
      name: _name.text.trim(),
      matchField: _matchField,
      keyword: _keyword.text.trim(),
      category: _category.text.trim(),
      priority: int.parse(_priority.text.trim()),
      enabled: _enabled,
    );
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final existing = widget.existing;
      final saved = existing == null ? await widget.api.create(draft) : await widget.api.update(existing.id, draft);
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = readableTxnRuleError(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    final available = MediaQuery.sizeOf(context).height * 0.92 - insets;
    final maxHeight = available < 240 ? 240.0 : available;
    return Padding(
      padding: EdgeInsets.only(bottom: insets),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
            child: Form(
              key: _formKey,
              autovalidateMode: AutovalidateMode.onUserInteraction,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _editing ? '编辑规则' : '新增规则',
                    style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '单条件：文本包含关键词即命中（忽略大小写、全角半角与多余空白）；不支持正则或布尔组合。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 14),
                  DropdownButtonFormField<String>(
                    key: const ValueKey<String>('txn-rule-form-field'),
                    initialValue: _matchField,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '匹配字段', border: OutlineInputBorder()),
                    items: <DropdownMenuItem<String>>[
                      for (final f in kTxnRuleMatchFields)
                        DropdownMenuItem<String>(value: f, child: Text(kTxnRuleMatchFieldLabels[f] ?? f, overflow: TextOverflow.ellipsis)),
                    ],
                    onChanged: _saving
                        ? null
                        : (v) {
                            if (v != null) setState(() => _matchField = v);
                          },
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const ValueKey<String>('txn-rule-form-keyword'),
                    controller: _keyword,
                    enabled: !_saving,
                    maxLength: kTxnRuleKeywordMax,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '关键词（必填）',
                      hintText: '如：星巴克、滴滴',
                      helperText: '包含即命中；首尾空白会被忽略，区分全角/半角与大小写由匹配时归一化处理',
                      border: OutlineInputBorder(),
                    ),
                    validator: _validateKeyword,
                  ),
                  const SizedBox(height: 8),
                  TextFormField(
                    key: const ValueKey<String>('txn-rule-form-category'),
                    controller: _category,
                    enabled: !_saving,
                    maxLength: kTxnRuleCategoryMax,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '命中后归入分类（必填）',
                      hintText: '如：餐饮·咖啡',
                      border: OutlineInputBorder(),
                    ),
                    validator: _validateCategory,
                  ),
                  const SizedBox(height: 8),
                  TextFormField(
                    key: const ValueKey<String>('txn-rule-form-name'),
                    controller: _name,
                    enabled: !_saving,
                    maxLength: kTxnRuleNameMax,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: '规则名称（可选）',
                      hintText: '仅用于在列表里辨认',
                      border: OutlineInputBorder(),
                    ),
                    validator: _validateName,
                  ),
                  const SizedBox(height: 8),
                  TextFormField(
                    key: const ValueKey<String>('txn-rule-form-priority'),
                    controller: _priority,
                    enabled: !_saving,
                    keyboardType: TextInputType.number,
                    inputFormatters: <TextInputFormatter>[FilteringTextInputFormatter.digitsOnly],
                    textInputAction: TextInputAction.done,
                    decoration: const InputDecoration(
                      labelText: '优先级（数字越大越先匹配）',
                      helperText: '默认 $kTxnRulePriorityDefault；同优先级时先创建的规则优先',
                      border: OutlineInputBorder(),
                    ),
                    validator: _validatePriority,
                  ),
                  SwitchListTile(
                    key: const ValueKey<String>('txn-rule-form-enabled'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('启用规则'),
                    subtitle: const Text('停用后新交易与「立即应用」都会跳过这条规则'),
                    value: _enabled,
                    onChanged: _saving
                        ? null
                        : (v) {
                            setState(() => _enabled = v);
                          },
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        _error!,
                        key: const ValueKey<String>('txn-rule-form-error'),
                        style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  const SizedBox(height: 4),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: OutlinedButton(
                          key: const ValueKey<String>('txn-rule-form-cancel'),
                          onPressed: _saving ? null : () => Navigator.of(context).pop(),
                          child: const Text('取消'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton(
                          key: const ValueKey<String>('txn-rule-form-save'),
                          onPressed: _saving ? null : _submit,
                          child: _saving
                              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Text('保存'),
                        ),
                      ),
                    ],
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

// ---------------------------------------------------------------------------
// 「立即应用」dry-run 预览 + 确认面板
// ---------------------------------------------------------------------------
class _ApplyPreviewSheet extends StatelessWidget {
  const _ApplyPreviewSheet({required this.preview});

  final TxnRuleApplyResult preview;

  Widget _stat(BuildContext context, String label, int value, {bool highlight = false}) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: highlight ? theme.colorScheme.primaryContainer : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('$value', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800)),
          Text(label, style: theme.textTheme.labelSmall),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.84;
    final matched = preview.matched;
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(color: theme.colorScheme.outlineVariant, borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const SizedBox(height: 12),
              Text('应用到未分类交易', style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text('预览结果（dry-run）：尚未写入任何数据。', style: theme.textTheme.bodySmall),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  _stat(context, '扫描的未分类支付交易', preview.scanned),
                  _stat(context, '预计命中', matched, highlight: matched > 0),
                  _stat(context, '确认后将补分类', matched),
                ],
              ),
              const SizedBox(height: 12),
              if (matched == 0)
                Text('没有命中的未分类交易，无需执行。', style: theme.textTheme.bodyMedium)
              else ...<Widget>[
                Text('命中样例（最多展示 20 条）', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                for (final s in preview.samples)
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '「${s.keyword}」→ ${s.category}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          <String>[
                            if (s.amount != null) '¥${s.amount!.toStringAsFixed(2)}',
                            if (s.counterparty != null && s.counterparty!.isNotEmpty) s.counterparty!,
                            if (s.note != null && s.note!.isNotEmpty) s.note!,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 4),
                Text(
                  '确认后只给这些未分类的支付交易补上分类，不覆盖已有分类、不触碰已删交易；对应规则的命中次数会随之增加。',
                  style: theme.textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: 14),
              if (matched == 0)
                FilledButton(
                  key: const ValueKey<String>('txn-rules-apply-close'),
                  onPressed: () => Navigator.of(context).pop(false),
                  child: const Text('知道了'),
                )
              else
                Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton(
                        key: const ValueKey<String>('txn-rules-apply-cancel'),
                        onPressed: () => Navigator.of(context).pop(false),
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        key: const ValueKey<String>('txn-rules-apply-confirm'),
                        onPressed: () => Navigator.of(context).pop(true),
                        child: Text('确认应用（$matched 条）'),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 删除确认面板
// ---------------------------------------------------------------------------
class _DeleteRuleSheet extends StatelessWidget {
  const _DeleteRuleSheet({required this.rule});

  final TxnRule rule;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(color: theme.colorScheme.outlineVariant, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 12),
            Text('删除规则', style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text('确定删除「${rule.keyword}」→ ${rule.category} 吗？', style: theme.textTheme.bodyLarge),
            const SizedBox(height: 6),
            Text('删除后这条规则不再生效，已自动归类的交易不会被改回；删除会释放一个名额。', style: theme.textTheme.bodySmall),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton(
                    key: const ValueKey<String>('txn-rule-delete-cancel'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: const Text('取消'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const ValueKey<String>('txn-rule-delete-confirm'),
                    style: FilledButton.styleFrom(backgroundColor: kDanger, foregroundColor: Colors.white),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: const Text('删除'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
