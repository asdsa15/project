// LifeOS v1.6 证件与保单保险箱页面。
//
// 约定：
//  - 列表只展示服务端返回的脱敏号码与到期状态，不持有明文；
//  - 点「查看明文」先弹出页面内二次确认（pubspec 未接入 local_auth，系统生物识别/设备凭证尚未接入，如实告知），
//    确认后才调用 reveal；本次会话只保留一条明文，30 秒倒计时结束自动隐藏（也支持立即隐藏、离开页面即清除）；
//  - 不使用 AlertDialog：表单、确认、审计全部用页面内面板/bottom sheet，SnackBar 只做结果提示；
//  - 所有列表/表单可滚动，窄屏下使用 Wrap/Expanded 避免溢出。

import 'dart:async';

import 'package:flutter/material.dart';

import '../services/sensitive_docs_service.dart';

Widget _infoChip(String text, Color bg, Color fg) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(20)),
    child: Text(text, style: TextStyle(fontSize: 11.5, color: fg)),
  );
}

class SensitiveDocsPage extends StatefulWidget {
  const SensitiveDocsPage({super.key, required this.api});

  final SensitiveDocsApi api;

  @override
  State<SensitiveDocsPage> createState() => _SensitiveDocsPageState();
}

class _SensitiveDocsPageState extends State<SensitiveDocsPage> {
  List<SensitiveDocItem> _items = [];
  bool _loading = true;
  String? _error;
  bool _vaultAvailable = true;
  String? _typeFilter;

  // 本次只保留一条明文：revealedId 对应的 reveal 结果在内存中短暂存在。
  String? _revealedId;
  SensitiveDocReveal? _revealed;
  Timer? _hideTimer;
  int _secondsLeft = 0;
  bool _hiddenNotice = false;
  String? _revealingId;
  String? _revealErrorId;
  String? _revealError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _hideTimer = null;
    _revealed = null;
    _revealedId = null;
    super.dispose();
  }

  String _friendlyError(Object e) {
    if (e is SensitiveDocsApiException) return e.message;
    return e.toString().replaceFirst('Exception: ', '');
  }

  Future<void> _load({bool showSpinner = true}) async {
    if (mounted && showSpinner) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    SensitiveVaultStatus? status;
    try {
      status = await widget.api.getStatus();
    } catch (_) {
      status = null; // 状态接口失败不阻塞列表；具体错误由列表/操作呈现
    }
    try {
      final items = await widget.api.listDocs(docType: _typeFilter);
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
        _error = null;
        if (status != null) {
          _vaultAvailable = status.available;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _friendlyError(e);
      });
    }
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_secondsLeft <= 1) {
        t.cancel();
        _hideRevealed(showNotice: true);
      } else {
        setState(() => _secondsLeft -= 1);
      }
    });
  }

  /// 清除内存中的明文并停止倒计时。
  void _hideRevealed({bool showNotice = false}) {
    _hideTimer?.cancel();
    _hideTimer = null;
    if (!mounted) return;
    final hadPlaintext = _revealed != null || _revealedId != null;
    setState(() {
      _revealed = null;
      _revealedId = null;
      _secondsLeft = 0;
      _hiddenNotice = showNotice && hadPlaintext;
    });
  }

  Future<void> _onRevealPressed(SensitiveDocItem item) async {
    if (_revealingId != null) return;
    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _RevealConfirmSheet(item: item),
    );
    if (confirmed != true || !mounted) return;
    // 新的查看：先清掉上一条明文与旧错误
    _hideTimer?.cancel();
    setState(() {
      _revealed = null;
      _revealedId = null;
      _secondsLeft = 0;
      _hiddenNotice = false;
      _revealingId = item.id;
      _revealErrorId = null;
      _revealError = null;
    });
    try {
      final r = await widget.api.revealDoc(item.id, purpose: '本人在私密环境查看：${item.title}');
      if (!mounted) return;
      final seconds = r.autoHideSeconds > 0 ? r.autoHideSeconds : kSensitiveDocAutoHideSeconds;
      setState(() {
        _revealingId = null;
        _revealedId = item.id;
        _revealed = r;
        _secondsLeft = seconds;
      });
      _startHideTimer();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _revealingId = null;
        _revealErrorId = item.id;
        _revealError = _friendlyError(e);
      });
    }
  }

  Future<void> _openForm({SensitiveDocItem? existing}) async {
    final saved = await showModalBottomSheet<SensitiveDocItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _DocFormSheet(api: widget.api, existing: existing),
    );
    if (saved == null || !mounted) return;
    if (_revealedId == saved.id) {
      // 记录内容已变，旧的明文展示作废
      _hideRevealed();
    }
    await _load(showSpinner: false);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(existing == null ? '已保存并加密（列表只显示脱敏号码）' : '已更新并重新加密')));
  }

  Future<void> _onDeletePressed(SensitiveDocItem item) async {
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _DeleteConfirmSheet(item: item),
    );
    if (ok != true || !mounted) return;
    try {
      await widget.api.deleteDoc(item.id);
      if (!mounted) return;
      if (_revealedId == item.id) _hideRevealed();
      await _load(showSpinner: false);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('已删除，密文已抹除；访问审计仍保留')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('删除失败：${_friendlyError(e)}')));
    }
  }

  Future<void> _openAudit(SensitiveDocItem item) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _AuditSheet(api: widget.api, doc: item),
    );
  }

  IconData _iconFor(String type) {
    switch (type) {
      case 'id_card':
        return Icons.badge_outlined;
      case 'passport':
        return Icons.menu_book_outlined;
      case 'insurance_policy':
        return Icons.health_and_safety_outlined;
      default:
        return Icons.folder_shared_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final expiredCount = _items.where((e) => e.isExpired).length;
    final expiringCount = _items.where((e) => e.isExpiring).length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('证件与保单'),
        actions: [
          IconButton(
            key: const ValueKey('sensitive-docs-refresh'),
            tooltip: '刷新',
            onPressed: _loading ? null : () => _load(),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const ValueKey('sensitive-docs-add'),
        onPressed: () => _openForm(),
        icon: const Icon(Icons.add),
        label: const Text('新增'),
      ),
      body: _buildBody(scheme, expiredCount, expiringCount),
    );
  }

  Widget _buildBody(ColorScheme scheme, int expiredCount, int expiringCount) {
    if (_loading && _items.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 12),
            Text('正在读取保险箱…'),
          ],
        ),
      );
    }
    if (_error != null && _items.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        children: [
          const SizedBox(height: 40),
          Icon(Icons.cloud_off_outlined, size: 48, color: scheme.onSurfaceVariant),
          const SizedBox(height: 12),
          Text('加载失败', textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: scheme.error)),
          const SizedBox(height: 14),
          Center(
            child: FilledButton.tonalIcon(
              key: const ValueKey('sensitive-docs-retry'),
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
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 96),
        children: [
          // 如实说明生物识别现状
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline, size: 18, color: scheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    kSensitiveDocBiometricNotice,
                    style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          if (!_vaultAvailable) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '服务端尚未配置加密密钥（LIFEOS_VAULT_KEY），新增、编辑与查看明文暂不可用；系统不会以明文回退保存。',
                key: const ValueKey('vault-unavailable-banner'),
                style: TextStyle(fontSize: 12.5, height: 1.45, color: scheme.onErrorContainer),
              ),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text('刷新失败：$_error', style: TextStyle(fontSize: 12.5, color: scheme.onErrorContainer)),
                  ),
                  TextButton(onPressed: () => _load(), child: const Text('重试')),
                ],
              ),
            ),
          ],
          if (_hiddenNotice) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('reveal-hidden-notice'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                '明文已自动隐藏（满 30 秒）。再次查看需重新确认并记录审计。',
                style: TextStyle(fontSize: 12.5, color: scheme.onSecondaryContainer),
              ),
            ),
          ],
          if (_items.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                _infoChip('共 ${_items.length} 条 · 仅脱敏显示', scheme.secondaryContainer, scheme.onSecondaryContainer),
                if (expiredCount > 0) _infoChip('已过期 $expiredCount', scheme.errorContainer, scheme.onErrorContainer),
                if (expiringCount > 0) _infoChip('即将到期 $expiringCount', scheme.tertiaryContainer, scheme.onTertiaryContainer),
              ],
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ChoiceChip(
                label: const Text('全部'),
                selected: _typeFilter == null,
                onSelected: (_) {
                  if (_typeFilter == null) return;
                  setState(() => _typeFilter = null);
                  _load();
                },
              ),
              for (final t in kSensitiveDocTypes)
                ChoiceChip(
                  label: Text(sensitiveDocTypeLabel(t)),
                  selected: _typeFilter == t,
                  onSelected: (_) {
                    if (_typeFilter == t) return;
                    setState(() => _typeFilter = t);
                    _load();
                  },
                ),
            ],
          ),
          if (_loading) const Padding(padding: EdgeInsets.only(top: 10), child: LinearProgressIndicator()),
          const SizedBox(height: 8),
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 16),
              child: Column(
                children: [
                  Icon(Icons.lock_outline, size: 48, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 12),
                  Text(
                    _typeFilter == null ? '还没有证件或保单' : '该类型下暂无记录',
                    key: const ValueKey('sensitive-docs-empty'),
                    style: Theme.of(context).textTheme.titleMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '身份证、护照、保单号与安全备注只以密文保存；列表仅显示脱敏号码。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12.5, height: 1.45, color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.tonalIcon(
                    key: const ValueKey('sensitive-docs-empty-add'),
                    onPressed: () => _openForm(),
                    icon: const Icon(Icons.add),
                    label: const Text('新增第一条'),
                  ),
                ],
              ),
            )
          else
            ..._items.map(_buildDocCard),
        ],
      ),
    );
  }

  List<Color> _expiryColors(String status, ColorScheme scheme) {
    switch (status) {
      case 'expired':
        return [scheme.errorContainer, scheme.onErrorContainer];
      case 'expiring':
        return [scheme.tertiaryContainer, scheme.onTertiaryContainer];
      case 'ok':
        return [scheme.secondaryContainer, scheme.onSecondaryContainer];
      case 'none':
      default:
        return [scheme.surfaceContainerHighest, scheme.onSurfaceVariant];
    }
  }

  Widget _buildDocCard(SensitiveDocItem item) {
    final scheme = Theme.of(context).colorScheme;
    final expiryColors = _expiryColors(item.expiryStatus, scheme);
    final isRevealing = _revealingId == item.id;
    final isRevealed = _revealedId == item.id && _revealed != null;
    final subParts = <String>[
      if (item.holder.isNotEmpty) '持有人 ${item.holder}',
      if (item.issuer.isNotEmpty) '签发 ${item.issuer}',
    ];
    return Card(
      key: ValueKey('doc-card-${item.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(_iconFor(item.docType), color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(item.typeLabel, style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
            if (subParts.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(subParts.join(' · '), style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant)),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _infoChip('到期状态：${item.expiryLabel}', expiryColors[0], expiryColors[1]),
                _infoChip('证件号 ${item.maskedDocNo}', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
                if (item.hasPolicyNo || item.policyNoMasked.isNotEmpty)
                  _infoChip('保单号 ${item.maskedPolicyNo}', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
                if (item.hasNote) _infoChip('含安全备注（已加密）', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
                if (item.expiryDate != null) _infoChip('到期日 ${item.expiryDate}', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
                if (item.attachments.isNotEmpty) _infoChip('附件 ${item.attachments.length} 个', scheme.surfaceContainerHighest, scheme.onSurfaceVariant),
              ],
            ),
            if (_revealErrorId == item.id && _revealError != null) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(8)),
                child: Text(
                  '查看明文失败：$_revealError',
                  key: const ValueKey('reveal-error'),
                  style: TextStyle(fontSize: 12.5, color: scheme.onErrorContainer),
                ),
              ),
            ],
            if (isRevealed) ...[
              const SizedBox(height: 8),
              _buildRevealedPanel(_revealed!, scheme),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 4,
              runSpacing: 0,
              children: [
                TextButton.icon(
                  key: ValueKey('reveal-btn-${item.id}'),
                  onPressed: _revealingId != null ? null : () => _onRevealPressed(item),
                  icon: isRevealing
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.lock_open_outlined, size: 17),
                  label: Text(isRevealing ? '解密中…' : '查看明文'),
                ),
                TextButton.icon(
                  key: ValueKey('audit-btn-${item.id}'),
                  onPressed: () => _openAudit(item),
                  icon: const Icon(Icons.history, size: 17),
                  label: const Text('审计记录'),
                ),
                TextButton.icon(
                  key: ValueKey('edit-btn-${item.id}'),
                  onPressed: () => _openForm(existing: item),
                  icon: const Icon(Icons.edit_outlined, size: 17),
                  label: const Text('编辑'),
                ),
                TextButton.icon(
                  key: ValueKey('delete-btn-${item.id}'),
                  onPressed: () => _onDeletePressed(item),
                  icon: const Icon(Icons.delete_outline, size: 17),
                  label: const Text('删除'),
                  style: TextButton.styleFrom(foregroundColor: scheme.error),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRevealedPanel(SensitiveDocReveal r, ColorScheme scheme) {
    Widget row(String label, String value) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant)),
            SelectableText(value, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, height: 1.35)),
          ],
        ),
      );
    }

    return Container(
      key: const ValueKey('revealed-plaintext'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.tertiary),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 2,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('明文（仅本次显示）', style: TextStyle(fontWeight: FontWeight.w700, color: scheme.onTertiaryContainer)),
              Text(
                '$_secondsLeft 秒后自动隐藏',
                key: const ValueKey('reveal-countdown'),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: scheme.onTertiaryContainer),
              ),
            ],
          ),
          const SizedBox(height: 8),
          row('证件号/保单号', r.docNo.isEmpty ? '（空）' : r.docNo),
          if (r.policyNo != null && r.policyNo!.isNotEmpty) row('保单号', r.policyNo!),
          if (r.note != null && r.note!.isNotEmpty) row('安全备注', r.note!),
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              TextButton.icon(
                key: const ValueKey('reveal-hide-btn'),
                onPressed: () => _hideRevealed(),
                icon: const Icon(Icons.visibility_off_outlined, size: 16),
                label: const Text('立即隐藏'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 二次确认面板（替代系统生物识别；不是 AlertDialog）
// ---------------------------------------------------------------------------
class _RevealConfirmSheet extends StatelessWidget {
  const _RevealConfirmSheet({required this.item});
  final SensitiveDocItem item;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.fingerprint, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('查看「${item.title}」明文', style: Theme.of(context).textTheme.titleMedium),
                ),
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(false),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
              child: const Text(
                '当前版本未接入系统生物识别/设备凭证（未引入 local_auth），以下为页面内二次确认，安全强度低于指纹/人脸校验。',
                style: TextStyle(fontSize: 12.5, height: 1.45),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '确认后将向服务端请求解密一次，明文仅在本次页面短暂显示 $kSensitiveDocAutoHideSeconds 秒，并写入访问审计（记录谁、何时、哪条、用途）。请确保周围无人偷看，不要截图或转发。',
              style: TextStyle(fontSize: 12.5, height: 1.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('reveal-confirm-btn'),
              onPressed: () => Navigator.of(context).pop(true),
              icon: const Icon(Icons.visibility_outlined, size: 18),
              label: const Text(kSensitiveDocRevealConfirmText),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 删除确认面板
// ---------------------------------------------------------------------------
class _DeleteConfirmSheet extends StatelessWidget {
  const _DeleteConfirmSheet({required this.item});
  final SensitiveDocItem item;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('删除「${item.title}」？', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              '删除后列表不再显示，服务端会抹除密文与脱敏号码；历史访问审计仍保留，便于追溯。此操作不可在 App 内撤销。',
              style: TextStyle(fontSize: 13, height: 1.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('delete-confirm-btn'),
              style: FilledButton.styleFrom(backgroundColor: scheme.error, foregroundColor: scheme.onError),
              onPressed: () => Navigator.of(context).pop(true),
              icon: const Icon(Icons.delete_outline, size: 18),
              label: const Text('确认删除'),
            ),
            const SizedBox(height: 6),
            TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('取消')),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 新增/编辑表单（bottom sheet，页内滚动；EditableText 长按粘贴/输入法由系统处理）
// ---------------------------------------------------------------------------
class _DocFormSheet extends StatefulWidget {
  const _DocFormSheet({required this.api, this.existing});
  final SensitiveDocsApi api;
  final SensitiveDocItem? existing;

  @override
  State<_DocFormSheet> createState() => _DocFormSheetState();
}

class _DocFormSheetState extends State<_DocFormSheet> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _docNoCtrl;
  late final TextEditingController _policyNoCtrl;
  late final TextEditingController _holderCtrl;
  late final TextEditingController _issuerCtrl;
  late final TextEditingController _issuedAtCtrl;
  late final TextEditingController _expiryDateCtrl;
  late final TextEditingController _noteCtrl;
  late String _docType;
  late int _remindDays;
  bool _saving = false;
  String? _formError;

  bool get _isCreate => widget.existing == null;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _titleCtrl = TextEditingController(text: e?.title ?? '');
    _docNoCtrl = TextEditingController();
    _policyNoCtrl = TextEditingController();
    _holderCtrl = TextEditingController(text: e?.holder ?? '');
    _issuerCtrl = TextEditingController(text: e?.issuer ?? '');
    _issuedAtCtrl = TextEditingController(text: e?.issuedAt ?? '');
    _expiryDateCtrl = TextEditingController(text: e?.expiryDate ?? '');
    _noteCtrl = TextEditingController();
    _docType = e?.docType ?? 'id_card';
    _remindDays = kSensitiveDocRemindDays.contains(e?.remindDays) ? e!.remindDays : 30;
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _docNoCtrl.dispose();
    _policyNoCtrl.dispose();
    _holderCtrl.dispose();
    _issuerCtrl.dispose();
    _issuedAtCtrl.dispose();
    _expiryDateCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final draft = SensitiveDocDraft(
      title: _titleCtrl.text,
      docType: _docType,
      docNo: _docNoCtrl.text,
      policyNo: _policyNoCtrl.text,
      holder: _holderCtrl.text,
      issuer: _issuerCtrl.text,
      issuedAt: _issuedAtCtrl.text,
      expiryDate: _expiryDateCtrl.text,
      note: _noteCtrl.text,
      remindDays: _remindDays,
    );
    final errors = validateSensitiveDocDraft(draft, isCreate: _isCreate);
    if (errors.isNotEmpty) {
      setState(() => _formError = errors.values.join('\n'));
      return;
    }
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      final saved = _isCreate
          ? await widget.api.createDoc(draft)
          : await widget.api.updateDoc(widget.existing!.id, draft);
      if (!mounted) return;
      Navigator.of(context).pop(saved);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = e is SensitiveDocsApiException ? e.message : e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Widget _field(
    TextEditingController ctrl,
    String label,
    String keyName, {
    String? hint,
    String? helper,
    int maxLines = 1,
    TextInputType? keyboardType,
    bool obscure = false,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        key: ValueKey(keyName),
        controller: ctrl,
        maxLines: obscure ? 1 : maxLines,
        obscureText: obscure,
        keyboardType: keyboardType,
        textInputAction: maxLines > 1 ? TextInputAction.newline : TextInputAction.next,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 2,
          border: const OutlineInputBorder(),
          isDense: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.existing;
    final scheme = Theme.of(context).colorScheme;
    final media = MediaQuery.of(context);
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: media.size.height * 0.9),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(_isCreate ? '新增证件/保单' : '编辑证件/保单', style: Theme.of(context).textTheme.titleMedium),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '证件号、保单号与安全备注会由服务端加密后保存；编辑时敏感字段留空表示保持原值。',
                style: TextStyle(fontSize: 12, height: 1.45, color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              _field(_titleCtrl, '标题 *', 'form-title', hint: '如：本人身份证 / 家庭医疗险'),
              DropdownButtonFormField<String>(
                key: const ValueKey('form-docType'),
                initialValue: kSensitiveDocTypes.contains(_docType) ? _docType : 'other',
                isExpanded: true,
                decoration: const InputDecoration(labelText: '证件类型', border: OutlineInputBorder(), isDense: true),
                items: [
                  for (final t in kSensitiveDocTypes) DropdownMenuItem(value: t, child: Text(sensitiveDocTypeLabel(t))),
                ],
                onChanged: _saving ? null : (v) => setState(() => _docType = v ?? 'other'),
              ),
              const SizedBox(height: 10),
              _field(
                _docNoCtrl,
                _isCreate ? '证件号/保单号 *' : '证件号/保单号（留空不修改）',
                'form-docNo',
                hint: _isCreate ? '如：110101199001011234' : '当前：${e?.maskedDocNo ?? ''}',
                obscure: true,
              ),
              _field(
                _policyNoCtrl,
                '保单号（可选）',
                'form-policyNo',
                hint: !_isCreate && (e?.hasPolicyNo ?? false) ? '留空保持当前：${e?.maskedPolicyNo ?? ''}' : '仅保险保单需要',
              ),
              _field(_holderCtrl, '持有人（可选）', 'form-holder', hint: '如：张三'),
              _field(_issuerCtrl, '签发机构（可选）', 'form-issuer', hint: '如：北京市公安局 / 某某保险公司'),
              _field(_issuedAtCtrl, '签发日期（可选）', 'form-issuedAt', hint: 'YYYY-MM-DD', keyboardType: TextInputType.datetime),
              _field(_expiryDateCtrl, '到期日期（可选）', 'form-expiryDate', hint: 'YYYY-MM-DD', keyboardType: TextInputType.datetime),
              Text('到期提前提醒', style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final d in kSensitiveDocRemindDays)
                    ChoiceChip(
                      key: ValueKey('form-remind-$d'),
                      label: Text('$d 天'),
                      selected: _remindDays == d,
                      onSelected: _saving ? null : (_) => setState(() => _remindDays = d),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              _field(
                _noteCtrl,
                '安全备注（可选，加密保存）',
                'form-note',
                hint: !_isCreate && (e?.hasNote ?? false) ? '留空保持当前已加密的安全备注' : '如：保险受益人、理赔电话、存放位置',
                maxLines: 3,
              ),
              if (_formError != null) ...[
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: scheme.errorContainer, borderRadius: BorderRadius.circular(8)),
                  child: Text(
                    _formError!,
                    key: const ValueKey('form-error'),
                    style: TextStyle(fontSize: 12.5, height: 1.45, color: scheme.onErrorContainer),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              const SizedBox(height: 4),
              FilledButton.icon(
                key: const ValueKey('form-save-btn'),
                onPressed: _saving ? null : _submit,
                icon: _saving
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.lock_outline, size: 18),
                label: Text(_saving ? '加密保存中…' : (_isCreate ? '加密保存' : '保存修改')),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 审计记录面板（仅动作元数据，不含明文）
// ---------------------------------------------------------------------------
class _AuditSheet extends StatefulWidget {
  const _AuditSheet({required this.api, required this.doc});
  final SensitiveDocsApi api;
  final SensitiveDocItem doc;

  @override
  State<_AuditSheet> createState() => _AuditSheetState();
}

class _AuditSheetState extends State<_AuditSheet> {
  late Future<List<SensitiveDocAuditItem>> _future;

  @override
  void initState() {
    super.initState();
    _future = widget.api.listAudit(widget.doc.id);
  }

  void _reload() {
    setState(() => _future = widget.api.listAudit(widget.doc.id));
  }

  String _shortTime(String at) {
    final s = at.trim();
    if (s.isEmpty) return '时间未知';
    return s.replaceFirst('T', ' ').replaceFirst(RegExp(r'\.\d+'), '').replaceFirst(RegExp(r'Z$'), ' UTC');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final height = MediaQuery.of(context).size.height * 0.72;
    return SizedBox(
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
            child: Row(
              children: [
                Icon(Icons.history, color: scheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '访问审计 · ${widget.doc.title}',
                    style: Theme.of(context).textTheme.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(tooltip: '关闭', onPressed: () => Navigator.of(context).pop(), icon: const Icon(Icons.close)),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              '只记录查看明文的动作（谁、何时、哪条、用途），不记录任何明文内容。',
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: FutureBuilder<List<SensitiveDocAuditItem>>(
              future: _future,
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snap.hasError) {
                  final e = snap.error;
                  final msg = e is SensitiveDocsApiException ? e.message : '审计记录加载失败，请稍后重试';
                  return SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        Text('审计记录加载失败：$msg', textAlign: TextAlign.center, style: TextStyle(color: scheme.error)),
                        const SizedBox(height: 10),
                        FilledButton.tonalIcon(
                          key: const ValueKey('audit-retry'),
                          onPressed: _reload,
                          icon: const Icon(Icons.refresh),
                          label: const Text('重试'),
                        ),
                      ],
                    ),
                  );
                }
                final items = snap.data ?? const <SensitiveDocAuditItem>[];
                if (items.isEmpty) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        '暂无查看记录。只有成功点「查看明文」并解密后才会写入审计。',
                        key: const ValueKey('audit-empty'),
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, height: 1.5, color: scheme.onSurfaceVariant),
                      ),
                    ),
                  );
                }
                return ListView.separated(
                  key: const ValueKey('audit-list'),
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final a = items[i];
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _infoChip(a.actionLabel, scheme.tertiaryContainer, scheme.onTertiaryContainer),
                              Text(a.actorName.isEmpty ? a.actorId : a.actorName, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text('用途：${a.purpose.isEmpty ? '未填写' : a.purpose}', style: const TextStyle(fontSize: 12.5, height: 1.4)),
                          const SizedBox(height: 2),
                          Text(_shortTime(a.at), style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant)),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
