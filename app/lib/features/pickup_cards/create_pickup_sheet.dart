// ignore_for_file: deprecated_member_use
// 发起家庭代取：选择我的包裹（从包裹详情进入时已带入当前包裹）→ 服务端脱敏预览
// → 确认共享内容并创建 → 把卡片引用发到家庭群（发送失败只重发同一引用，不重新创建）。

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/api_client.dart';
import '../../services/app_state.dart';
import '../../theme/tokens.dart';
import 'pickup_cards_api.dart';
import 'pickup_cards_models.dart';
import 'pickup_cards_widgets.dart';

DateTime _pickupDefaultDeadline() {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day + 1, 20);
}

class CreatePickupSheet extends StatefulWidget {
  const CreatePickupSheet({
    super.key,
    required this.state,
    this.initialPackage,
  });

  final AppState state;

  /// 从快递详情“请家人代取”进入时带入的当前包裹：直接进入确认步骤，不再让用户选包裹。
  /// 为空时保持原流程（从“我的包裹”里选）。
  final Map<String, dynamic>? initialPackage;

  @override
  State<CreatePickupSheet> createState() => _CreatePickupSheetState();
}

class _CreatePickupSheetState extends State<CreatePickupSheet> {
  late final PickupCardsApi _api;
  final TextEditingController _noteController = TextEditingController();

  DateTime _deadline = _pickupDefaultDeadline();
  Map<String, dynamic>? _selectedPackage;
  String? _lastSelectedPackageId;
  PickupPreview? _preview;
  bool _loadingPreview = false;
  String? _previewError;
  bool _creating = false;
  String? _createError;
  bool _refreshingPackages = false;
  String? _packagesError;
  int _previewGeneration = 0;

  /// 已创建但还没成功发到家庭群的卡片：之后只重发这张卡的引用，绝不重新创建。
  PickupCard? _createdCard;
  bool _sharing = false;
  String? _shareError;

  bool get _locked => _creating || _sharing || _createdCard != null;

  @override
  void initState() {
    super.initState();
    _api = PickupCardsApi(widget.state);
    widget.state.addListener(_onStateChanged);
    // 等首帧结束再刷新：面板挂载时页面可能正在构建，此刻同步资源会
    // notifyListeners 并让父级 AnimatedBuilder 在 build 阶段 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_refreshPackages());
    });
    final initial = widget.initialPackage;
    final initialId = initial?['id']?.toString() ?? '';
    if (initial != null && initialId.isNotEmpty) {
      _selectedPackage = initial;
      _lastSelectedPackageId = initialId;
      _previewGeneration++;
      _loadingPreview = true;
      unawaited(_fetchPreview(_previewGeneration));
    }
  }

  @override
  void dispose() {
    _previewGeneration++;
    widget.state.removeListener(_onStateChanged);
    _noteController.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) setState(() {});
  }

  // -------------------------------------------------------------------------
  // 包裹列表
  // -------------------------------------------------------------------------

  Future<void> _refreshPackages() async {
    if (_refreshingPackages) return;
    setState(() {
      _refreshingPackages = true;
      _packagesError = null;
    });
    try {
      await widget.state.syncResource('packages');
      if (!mounted) return;
      setState(() => _refreshingPackages = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _refreshingPackages = false;
        _packagesError = '包裹同步失败，下面显示的是上次同步结果，可点“刷新”重试。';
      });
    }
  }

  List<Map<String, dynamic>> get _myPackages {
    final rows = widget.state.packages;
    final me = widget.state.currentMember?['id']?.toString();
    if (me == null || me.isEmpty) {
      return List<Map<String, dynamic>>.from(rows);
    }
    return rows.where((row) {
      final owner = row['owner_id']?.toString();
      return owner == null || owner.isEmpty || owner == me;
    }).toList(growable: false);
  }

  bool _isDelivered(Map<String, dynamic> pkg) =>
      pkg['status']?.toString() == 'delivered';

  String _packageSubtitle(Map<String, dynamic> pkg) {
    final parts = <String>[
      pickupPackageStatusLabel(pkg['status']?.toString()),
    ];
    final station = safeSharedStation(pkg['pickup_station']?.toString());
    if (station != null) parts.add(station);
    return parts.join(' · ');
  }

  // -------------------------------------------------------------------------
  // 预览与创建
  // -------------------------------------------------------------------------

  String? get _noteProblem => pickupNoteProblem(_noteController.text);

  bool get _deadlineValid => _deadline.isAfter(DateTime.now());

  bool get _canSubmit {
    final preview = _preview;
    return !_creating &&
        !_sharing &&
        _createdCard == null &&
        !_loadingPreview &&
        _previewError == null &&
        preview != null &&
        preview.canCreate &&
        _selectedPackage != null &&
        _deadlineValid &&
        _noteProblem == null;
  }

  Future<void> _selectPackage(Map<String, dynamic> pkg) async {
    if (_creating) return;
    final packageId = pkg['id']?.toString() ?? '';
    if (packageId.isEmpty) {
      setState(() => _createError = '这个包裹缺少编号，无法发起代取。');
      return;
    }
    if (_isDelivered(pkg)) {
      setState(() => _createError = '包裹已签收，无需再发起代取。');
      return;
    }
    FocusScope.of(context).unfocus();
    final samePackage = _lastSelectedPackageId == packageId;
    final generation = ++_previewGeneration;
    setState(() {
      _selectedPackage = pkg;
      _lastSelectedPackageId = packageId;
      _preview = null;
      _loadingPreview = true;
      _previewError = null;
      _createError = null;
      if (!samePackage) {
        _deadline = _pickupDefaultDeadline();
        _noteController.clear();
      }
    });
    await _fetchPreview(generation);
  }

  Future<void> _fetchPreview(int generation) async {
    final pkg = _selectedPackage;
    if (pkg == null) return;
    final packageId = pkg['id']?.toString() ?? '';
    final rawNote = _noteController.text;
    final safeNote = pickupNoteProblem(rawNote) == null ? rawNote : null;
    try {
      final preview = await _api.preview(
        packageId: packageId,
        pickupBy: _deadline,
        note: safeNote,
      );
      if (!mounted || generation != _previewGeneration) return;
      setState(() {
        _preview = preview;
        _loadingPreview = false;
        _previewError = null;
      });
    } catch (error) {
      if (!mounted || generation != _previewGeneration) return;
      setState(() {
        _loadingPreview = false;
        _previewError = describePickupError(
          error,
          fallback: '预览失败，请检查网络后重试。',
        );
      });
    }
  }

  void _retryPreview() {
    if (_selectedPackage == null || _loadingPreview || _locked) return;
    final generation = ++_previewGeneration;
    setState(() {
      _loadingPreview = true;
      _previewError = null;
      _createError = null;
    });
    unawaited(_fetchPreview(generation));
  }

  void _refreshPreviewForDeadline() {
    if (_selectedPackage == null || !_deadlineValid || _creating) return;
    final generation = ++_previewGeneration;
    setState(() {
      _loadingPreview = true;
      _previewError = null;
    });
    unawaited(_fetchPreview(generation));
  }

  void _backToPackages() {
    if (_locked) return;
    FocusScope.of(context).unfocus();
    _previewGeneration++;
    setState(() {
      _selectedPackage = null;
      _preview = null;
      _previewError = null;
      _loadingPreview = false;
      _createError = null;
    });
  }

  Future<void> _pickDate() async {
    if (_locked) return;
    final now = DateTime.now();
    final initial = _deadline.isBefore(now) ? now : _deadline;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: DateTime(now.year, now.month, now.day + 90),
      helpText: '选择取件截止日期',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked == null || !mounted) return;
    final time = TimeOfDay.fromDateTime(_deadline);
    final candidate = DateTime(
      picked.year,
      picked.month,
      picked.day,
      time.hour,
      time.minute,
    );
    if (!candidate.isAfter(DateTime.now())) {
      setState(() => _createError = '截止时间需要晚于现在，请调整日期或时间。');
      return;
    }
    setState(() {
      _deadline = candidate;
      _createError = null;
    });
    _refreshPreviewForDeadline();
  }

  Future<void> _pickTime() async {
    if (_locked) return;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_deadline),
      helpText: '选择取件截止时间',
      cancelText: '取消',
      confirmText: '确定',
    );
    if (picked == null || !mounted) return;
    final candidate = DateTime(
      _deadline.year,
      _deadline.month,
      _deadline.day,
      picked.hour,
      picked.minute,
    );
    if (!candidate.isAfter(DateTime.now())) {
      setState(() => _createError = '截止时间需要晚于现在，请调整日期或时间。');
      return;
    }
    setState(() {
      _deadline = candidate;
      _createError = null;
    });
    _refreshPreviewForDeadline();
  }

  String _createErrorMessage(ApiException error) {
    switch (error.code) {
      case 'active_card_exists':
        return '这个包裹已有进行中的代取卡，请回列表查看最新状态。';
      case 'package_delivered':
        return '包裹已签收，无需再发起代取。';
      case 'not_found':
        return '包裹不存在或不属于当前成员，请更换包裹或刷新包裹列表。';
      default:
        return describePickupError(error, fallback: '创建失败，请稍后重试。');
    }
  }

  Future<void> _submit() async {
    final noteIssue = _noteProblem;
    if (noteIssue != null) {
      setState(() => _createError = noteIssue);
      return;
    }
    if (!_canSubmit) return;
    final selected = _selectedPackage;
    final preview = _preview;
    if (selected == null || preview == null) return;
    final packageId = selected['id']?.toString() ?? '';
    if (packageId.isEmpty || packageId != preview.packageId) {
      setState(() => _createError = '包裹信息已变化，请重新选择包裹或刷新预览。');
      return;
    }
    if (!preview.canCreate) {
      setState(() {
        _createError = preview.activeCardId != null
            ? '这个包裹已有进行中的代取卡，请回列表查看最新状态。'
            : '这张卡暂时不能创建，请重新选择包裹。';
      });
      return;
    }
    final note = _noteController.text.trim();
    FocusScope.of(context).unfocus();
    setState(() {
      _creating = true;
      _createError = null;
      _shareError = null;
    });
    try {
      final card = await _api.create(
        packageId: packageId,
        pickupBy: _deadline,
        note: note.isEmpty ? null : note,
      );
      if (!mounted) return;
      await _shareCreatedCard(card);
    } on ApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _createError = _createErrorMessage(error);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _createError = describePickupError(
          error,
          fallback: '创建失败，请检查网络后重试。',
        );
      });
    }
  }

  /// 创建成功后把卡片引用发到家庭群；失败时留在本页，只允许重发同一张卡（同一引用）。
  Future<void> _shareCreatedCard(PickupCard card) async {
    if (!mounted) return;
    setState(() {
      _createdCard = card;
      _creating = false;
      _sharing = true;
      _shareError = null;
    });
    try {
      final result = await _api.shareToFamilyChat(card.id);
      if (!mounted) return;
      setState(() {
        _createdCard = result.card;
        _sharing = false;
      });
      Navigator.of(context).pop(result.card);
    } on ApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _sharing = false;
        _shareError = describePickupError(
          error,
          fallback: '发到家庭群失败，请检查网络后重试。',
        );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _sharing = false;
        _shareError = describePickupError(
          error,
          fallback: '发到家庭群失败，请检查网络后重试。',
        );
      });
    }
  }

  Future<void> _resendShare() async {
    final card = _createdCard;
    if (card == null || _sharing || _creating) return;
    await _shareCreatedCard(card);
  }

  // -------------------------------------------------------------------------
  // 界面
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final onPackageStep = _selectedPackage == null;
    final created = _createdCard != null;
    return PopScope(
      canPop: !_creating && !_sharing,
      child: PickupSheetFrame(
        title: onPackageStep
            ? '发起代取'
            : (created ? '代取卡已创建' : '确认共享内容'),
        onBack: onPackageStep || _locked ? null : _backToPackages,
        onClose: _locked ? null : () => Navigator.of(context).pop(_createdCard),
        child: onPackageStep ? _buildPackageStep(context) : _buildConfirmStep(context),
      ),
    );
  }

  Widget _buildPackageStep(BuildContext context) {
    final theme = Theme.of(context);
    final packages = _myPackages;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const PickupNoticeBanner(
            message: '只从自己名下的包裹发起。共享卡只包含脱敏标题、驿站简称、取件截止和你选择的备注；'
                '取件码、完整单号、手机号与原始备注不会出现在家庭共享里。',
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  '我的包裹',
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (_refreshingPackages)
                const Padding(
                  padding: EdgeInsets.only(right: 6),
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
              TextButton.icon(
                onPressed: _refreshingPackages || _creating ? null : _refreshPackages,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('刷新'),
              ),
            ],
          ),
          if (_packagesError != null) ...[
            PickupNoticeBanner(message: _packagesError!, tone: PickupNoticeTone.warning),
            const SizedBox(height: 10),
          ],
          if (packages.isEmpty)
            _buildNoPackages(context)
          else
            for (final pkg in packages)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _buildPackageTile(context, pkg),
              ),
          const SizedBox(height: 6),
          Text(
            '没有找到包裹？先到“快递”页添加或同步，再回来发起。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNoPackages(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final theme = Theme.of(context);
    if (_refreshingPackages) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 44),
        child: Center(
          child: Column(
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 12),
              Text('正在同步我的包裹…', style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      );
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        children: [
          Icon(Icons.inventory_2_outlined, size: 40, color: cs.onSurfaceVariant),
          const SizedBox(height: 10),
          Text(
            '没有可发起的包裹',
            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            '请先在快递页添加包裹，或连接服务器后刷新。',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _refreshingPackages || _creating ? null : _refreshPackages,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('刷新包裹'),
          ),
        ],
      ),
    );
  }

  Widget _buildPackageTile(BuildContext context, Map<String, dynamic> pkg) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final delivered = _isDelivered(pkg);
    final title = safeSharedTitle(pkg['title']?.toString());
    return Material(
      color: delivered
          ? cs.surfaceContainerLow.withValues(alpha: 0.55)
          : cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(kRadiusCard),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: delivered || _creating ? null : () => _selectPackage(pkg),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(kRadiusCard),
            border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.55)),
          ),
          child: Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: cs.primaryContainer.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(
                  Icons.inventory_2_outlined,
                  color: cs.onPrimaryContainer,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: delivered ? cs.onSurfaceVariant : cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _packageSubtitle(pkg),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (delivered)
                Text(
                  '已签收',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.outline,
                    fontWeight: FontWeight.w700,
                  ),
                )
              else
                Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConfirmStep(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final noteProblem = _noteProblem;
    final deadlineValid = _deadlineValid;
    final selected = _selectedPackage;
    final preview = _preview;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '已选包裹',
            style: theme.textTheme.labelMedium?.copyWith(color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 2),
          Text(
            selected == null
                ? '代取包裹'
                : safeSharedTitle(selected['title']?.toString()),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 12),
          _buildPreviewCard(context, preview),
          const SizedBox(height: 16),
          Text(
            '取件截止',
            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _locked ? null : _pickDate,
                  icon: const Icon(Icons.calendar_today_outlined, size: 18),
                  label: Text(
                    formatPickupDateOnly(_deadline),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  style: OutlinedButton.styleFrom(
                    alignment: Alignment.centerLeft,
                    minimumSize: const Size(0, 46),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: _locked ? null : _pickTime,
                icon: const Icon(Icons.schedule_outlined, size: 18),
                label: Text(formatPickupTimeOnly(_deadline)),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 46),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                ),
              ),
            ],
          ),
          if (!deadlineValid)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '截止时间需要晚于当前时间。',
                style: theme.textTheme.bodySmall?.copyWith(color: kDanger),
              ),
            ),
          const SizedBox(height: 16),
          Text(
            '给家人的留言（可选）',
            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _noteController,
            enabled: !_locked,
            maxLength: 120,
            minLines: 2,
            maxLines: 3,
            onChanged: (_) => setState(() => _createError = null),
            decoration: InputDecoration(
              hintText: '例如：放门卫室，谢谢～',
              helperText: '不要填写取件码、手机号、完整单号等凭证信息；原始快递备注不会共享。',
              helperMaxLines: 2,
              errorText: noteProblem,
              errorMaxLines: 2,
              filled: true,
              fillColor: cs.surfaceContainerLow,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(kRadiusControl),
                borderSide: BorderSide(color: cs.outlineVariant),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(kRadiusControl),
                borderSide: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: 0.75),
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: _loadingPreview ||
                      _locked ||
                      noteProblem != null ||
                      !deadlineValid
                  ? null
                  : _retryPreview,
              icon: _loadingPreview
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.visibility_outlined, size: 18),
              label: const Text('更新脱敏预览'),
            ),
          ),
          if (_createdCard != null) ...[
            PickupNoticeBanner(
              key: const ValueKey('pickup_create_created_notice'),
              message: _shareError == null
                  ? '代取卡已创建，正在发到家庭群…'
                  : '代取卡已创建，但发到家庭群没有成功：$_shareError'
                      ' 卡片已经存在，不需要重新创建；点“重发到家庭群”只会重发同一张卡的引用。',
              tone: _shareError == null
                  ? PickupNoticeTone.info
                  : PickupNoticeTone.warning,
            ),
            const SizedBox(height: 10),
          ],
          if (_createError != null && _createdCard == null) ...[
            PickupNoticeBanner(
              message: _createError!,
              tone: PickupNoticeTone.error,
            ),
            const SizedBox(height: 10),
          ],
          const SizedBox(height: 4),
          if (_createdCard != null)
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('pickup_create_resend'),
                onPressed: _sharing ? null : _resendShare,
                icon: _sharing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_outlined),
                label: Text(_sharing ? '正在重发…' : '重发到家庭群'),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                ),
              ),
            )
          else
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const ValueKey('pickup_create_submit'),
                onPressed: _canSubmit ? _submit : null,
                icon: _creating || _sharing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.send_outlined),
                label: Text(
                  _creating
                      ? '正在创建…'
                      : (_sharing ? '正在发到家庭群…' : '创建并发到家庭群'),
                ),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                ),
              ),
            ),
          const SizedBox(height: 8),
          Center(
            child: Text(
              '创建后会把代取卡引用发到家庭群，家人只能看到脱敏后的共享卡；取件码请留在你的私密消息里。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewCard(BuildContext context, PickupPreview? preview) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(kRadiusCard),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_awesome_outlined, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '家庭共享卡预览（已脱敏）',
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (_loadingPreview)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (_previewError != null) ...[
            PickupNoticeBanner(
              message: _previewError!,
              tone: PickupNoticeTone.error,
              onRetry: _creating || _loadingPreview ? null : _retryPreview,
              retryLabel: '重新预览',
            ),
            const SizedBox(height: 10),
          ],
          if (preview == null) ...[
            if (_loadingPreview)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: Column(
                    children: [
                      const CircularProgressIndicator(),
                      const SizedBox(height: 10),
                      Text(
                        '正在生成脱敏预览…',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else if (_previewError == null)
              Text(
                '正在准备预览…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
          ] else ...[
            Text(
              preview.displayTitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            _PreviewRow(
              icon: Icons.storefront_outlined,
              text: preview.displayStation ?? '驿站简称未提供或已隐藏',
            ),
            const SizedBox(height: 6),
            _PreviewRow(
              icon: Icons.schedule_outlined,
              text: '取件截止 ${formatPickupDeadlineLongFromIso(preview.pickupBy)}',
            ),
            const SizedBox(height: 6),
            _PreviewRow(
              icon: Icons.sticky_note_2_outlined,
              text: preview.displayNote ??
                  (preview.note != null ? '留言含敏感内容，已隐藏' : '未填写留言'),
            ),
            if (preview.anyRedacted) ...[
              const SizedBox(height: 10),
              const PickupNoticeBanner(
                message: '部分内容包含取件码、手机号或长数字，已自动隐藏；这些内容不会进入家庭共享卡。',
                tone: PickupNoticeTone.warning,
              ),
            ],
            if (!preview.canCreate) ...[
              const SizedBox(height: 10),
              PickupNoticeBanner(
                message: preview.activeCardId != null
                    ? '这个包裹已有进行中的代取卡，请回列表查看最新状态。'
                    : preview.packageStatus == 'delivered'
                        ? '包裹已签收，无需再发起代取。'
                        : '这张卡暂时不能创建，请重新选择包裹。',
                tone: PickupNoticeTone.warning,
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 16, color: cs.onSurfaceVariant),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(text, style: Theme.of(context).textTheme.bodyMedium),
        ),
      ],
    );
  }
}
