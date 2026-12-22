// v1.6 §13.3 审计日志与导出（管理员）。
//
// - 列表 GET /api/admin/audit，支持时间范围 / 模块 / 结果筛选，展示操作者、用途、范围、
//   摘要、结果与 AI 依据；
// - 导出 Markdown / JSON 需要有效的用途为 audit 的提权会话（X-Elevation-Id）；缺失时
//   给出开启提权的提示；
// - 支持复制到剪贴板与保存到本地导出目录；报告不含秘密原值。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../settings/settings_ui.dart';
import 'admin_elevation_page.dart';

class AdminAuditPage extends StatefulWidget {
  const AdminAuditPage({
    super.key,
    this.ops,
    this.store,
    this.exportDirectory,
    this.now,
  });

  final AdminOpsService? ops;
  final AdminElevationStore? store;
  final String? exportDirectory;
  final DateTime? now;

  @override
  State<AdminAuditPage> createState() => _AdminAuditPageState();
}

class _AdminAuditPageState extends State<AdminAuditPage> {
  late final AdminOpsService _ops;
  late final bool _ownsOps;
  late final AdminElevationStore _store;

  bool _loading = true;
  String? _error;
  List<AdminAuditEntry> _entries = const <AdminAuditEntry>[];
  String _range = 'all';
  String _module = '';
  String _result = '';
  bool _exporting = false;
  String? _exportHint;
  String? _exportContent;
  String _exportFormat = '';
  String? _exportPath;

  static const List<String> _knownModules = <String>[
    'diagnostics',
    'audit',
    'backup',
    'announcements',
    'sources',
    'weekly',
    'members',
  ];

  @override
  void initState() {
    super.initState();
    _ops = widget.ops ?? AdminOpsService();
    _ownsOps = widget.ops == null;
    _store = widget.store ?? AdminElevationStore.instance;
    _store.addListener(_onStoreChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _store.removeListener(_onStoreChanged);
    if (_ownsOps) _ops.close();
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) setState(() {});
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  String _messageOf(Object e) {
    if (e is AdminOpsApiException) return e.message;
    final raw = e.toString();
    return raw.startsWith('Exception: ') ? raw.substring(11) : raw;
  }

  String? _fromIso() {
    final now = widget.now ?? DateTime.now();
    switch (_range) {
      case '24h':
        return now.subtract(const Duration(hours: 24)).toUtc().toIso8601String();
      case '7d':
        return now.subtract(const Duration(days: 7)).toUtc().toIso8601String();
      default:
        return null;
    }
  }

  String? _elevationIdForRead() {
    final s = _store.session;
    return s?.id;
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      // 服务端不支持按 result 过滤（会忽略 result 参数），结果筛选在客户端完成。
      final page = await _ops.listAudit(
        fromIso: _fromIso(),
        module: _module.isEmpty ? null : _module,
        elevationId: _elevationIdForRead(),
      );
      if (!mounted) return;
      setState(() {
        _entries = page.entries;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = _messageOf(e);
        _loading = false;
      });
    }
  }

  List<AdminAuditEntry> get _visibleEntries {
    if (_result.isEmpty) return _entries;
    if (_result == 'ok') {
      return _entries.where((e) => e.isSuccess).toList(growable: false);
    }
    return _entries.where((e) => e.isFailure).toList(growable: false);
  }

  List<String> get _moduleChoices {
    final all = <String>[..._knownModules];
    for (final e in _entries) {
      if (e.module.isNotEmpty && !all.contains(e.module)) all.add(e.module);
    }
    return all;
  }

  /// 服务端审计导出的提权校验：purpose=audit，target=audit 或 audit.<module>。
  String get _exportTarget => _module.isEmpty ? 'audit' : 'audit.$_module';

  Future<void> _export(String format) async {
    if (_exporting) return;
    final session = _store.session;
    if (session == null || session.purpose != 'audit') {
      setState(() {
        _exportHint = '导出审计需要先开启用途为「审计」的临时提权（当前未开启或不匹配）。';
        _exportContent = null;
        _exportFormat = '';
        _exportPath = null;
      });
      return;
    }
    if (!ElevationScopes.allows(session.targetScope, _exportTarget)) {
      setState(() {
        _exportHint = '当前提权范围（${session.targetScope}）不包含导出目标 $_exportTarget，请重新开启范围包含 audit 的提权。';
        _exportContent = null;
        _exportFormat = '';
        _exportPath = null;
      });
      return;
    }
    setState(() {
      _exporting = true;
      _exportHint = null;
    });
    try {
      final content = await _ops.exportAudit(
        format: format,
        elevationId: session.id,
        fromIso: _fromIso(),
        module: _module.isEmpty ? null : _module,
      );
      if (!mounted) return;
      setState(() {
        _exporting = false;
        _exportContent = content;
        _exportFormat = format == 'json' ? 'json' : 'md';
        _exportHint = null;
        _exportPath = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exporting = false;
        _exportHint = _messageOf(e);
      });
    }
  }

  Future<void> _saveExport() async {
    final content = _exportContent;
    if (content == null) return;
    final now = widget.now ?? DateTime.now();
    final stamp = now.toUtc().toIso8601String().replaceAll(RegExp(r'[-:TZ.]'), '').substring(0, 14);
    final ext = _exportFormat == 'json' ? 'json' : 'md';
    try {
      final file = await AdminOpsExport.saveTextFile(
        'lifeos-audit-$stamp.$ext',
        content,
        directory: widget.exportDirectory,
      );
      if (!mounted) return;
      setState(() => _exportPath = file.path);
      _snack('已保存审计导出：${file.path}');
    } catch (_) {
      _snack('保存失败：无法写入文件');
    }
  }

  Future<void> _copyExport() async {
    final content = _exportContent;
    if (content == null) return;
    try {
      await Clipboard.setData(ClipboardData(text: content));
      _snack('已复制审计导出内容');
    } catch (_) {
      _snack('复制失败：无法访问剪贴板');
    }
  }

  void _openElevation() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AdminElevationPage(ops: _ops, store: _store),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final session = _store.session;
    final hasAuditPurpose = session != null && session.purpose == 'audit';
    final hasAuditScope = hasAuditPurpose && ElevationScopes.allows(session.targetScope, _exportTarget);
    final hasAuditElevation = hasAuditPurpose && hasAuditScope;
    final entries = _visibleEntries;
    return SettingsScaffold(
      title: '审计日志',
      bodyKey: const ValueKey('admin_audit_page'),
      children: [
        SettingsSectionLabel('筛选'),
        SettingsCard(
          padding: const EdgeInsets.all(12),
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final entry in const <(String, String)>[
                  ('all', '全部时间'),
                  ('24h', '最近 24 小时'),
                  ('7d', '最近 7 天'),
                ])
                  ChoiceChip(
                    key: ValueKey('audit-filter-range-${entry.$1}'),
                    label: Text(entry.$2),
                    selected: _range == entry.$1,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      setState(() => _range = entry.$1);
                      unawaited(_load());
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ChoiceChip(
                  key: const ValueKey('audit-filter-module-all'),
                  label: const Text('全部模块'),
                  selected: _module.isEmpty,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) {
                    setState(() => _module = '');
                    unawaited(_load());
                  },
                ),
                for (final m in _moduleChoices)
                  ChoiceChip(
                    key: ValueKey('audit-filter-module-$m'),
                    label: Text(m),
                    selected: _module == m,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      setState(() => _module = m);
                      unawaited(_load());
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final entry in const <(String, String, String)>[
                  ('', '全部结果', 'all'),
                  ('ok', '成功', 'ok'),
                  ('failed', '失败', 'failed'),
                ])
                  ChoiceChip(
                    key: ValueKey('audit-filter-result-${entry.$3}'),
                    label: Text(entry.$2),
                    selected: _result == entry.$1,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) {
                      setState(() => _result = entry.$1);
                    },
                  ),
              ],
            ),
          ],
        ),
        SettingsSectionLabel('导出（需要用途为「审计」的临时提权）'),
        SettingsCard(
          padding: const EdgeInsets.all(12),
          children: [
            if (!hasAuditElevation)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  session == null
                      ? '当前没有有效的提权会话。导出审计前请先开启用途为「审计」的临时提权。'
                      : !hasAuditPurpose
                          ? '当前提权用途为「${ElevationPurposes.labelOf(session.purpose)}」，导出审计需要用途「审计」。'
                          : '当前提权范围（${session.targetScope}）不包含导出目标 $_exportTarget，请重新开启范围包含 audit 的提权。',
                  key: const ValueKey('audit-elevation-hint'),
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '已激活审计提权（会话 ${session.id}，用途 audit，范围 ${session.targetScope}），导出会自动携带 X-Elevation-Id。',
                  key: const ValueKey('audit-elevation-active'),
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: cs.onSurfaceVariant),
                ),
              ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilledButton.icon(
                  key: const ValueKey('audit-export-md'),
                  onPressed: _exporting ? null : () => _export('md'),
                  icon: const Icon(Icons.description_outlined, size: 18),
                  label: const Text('导出 Markdown'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('audit-export-json'),
                  onPressed: _exporting ? null : () => _export('json'),
                  icon: const Icon(Icons.data_object_rounded, size: 18),
                  label: const Text('导出 JSON'),
                ),
                if (!hasAuditElevation)
                  TextButton.icon(
                    key: const ValueKey('audit-open-elevation'),
                    onPressed: _openElevation,
                    icon: const Icon(Icons.verified_user_outlined, size: 16),
                    label: const Text('去开启提权'),
                  ),
              ],
            ),
            if (_exportHint != null) ...[
              const SizedBox(height: 8),
              Text(
                _exportHint!,
                key: const ValueKey('audit-export-error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
            ],
            if (_exportContent != null) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      _exportContent!,
                      key: const ValueKey('audit-export-preview'),
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 11, height: 1.45),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('audit-export-copy'),
                    onPressed: _copyExport,
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('复制'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('audit-export-save'),
                    onPressed: _saveExport,
                    icon: const Icon(Icons.save_alt_rounded, size: 16),
                    label: const Text('保存到文件'),
                  ),
                ],
              ),
              if (_exportPath != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: SelectableText(
                    '已保存：$_exportPath',
                    key: const ValueKey('audit-export-path'),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ],
        ),
        SettingsSectionLabel('审计记录'),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 20),
            child: Center(child: CircularProgressIndicator(key: ValueKey('audit-loading'))),
          )
        else if (_error != null)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                '审计记录加载失败：$_error',
                key: const ValueKey('audit-error'),
                style: TextStyle(fontSize: 12.5, color: cs.error),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                key: const ValueKey('audit-retry'),
                onPressed: _load,
                child: const Text('重试'),
              ),
            ],
          )
        else if (entries.isEmpty)
          SettingsCard(
            padding: const EdgeInsets.all(12),
            children: [
              Text(
                '暂无审计记录',
                key: const ValueKey('audit-empty'),
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ],
          )
        else
          for (final e in entries) ...[
            _buildEntryTile(cs, e),
            const SizedBox(height: 8),
          ],
        const SizedBox(height: 6),
        const Padding(
          padding: EdgeInsets.symmetric(horizontal: 4),
          child: SettingsNote(
            '审计记录展示操作者、原因、对象范围、读取摘要、变更、结果、AI 依据与后续待办；'
            '导出仅支持受保护的专用通道，不包含密钥原值或成员私人明细。',
          ),
        ),
      ],
    );
  }

  Widget _buildEntryTile(ColorScheme cs, AdminAuditEntry e) {
    final failed = e.isFailure;
    final color = failed ? cs.error : cs.primary;
    final lines = <String>[
      if (e.operator.isNotEmpty) '操作者：${e.operator}',
      if (e.purpose.isNotEmpty) '用途：${e.purpose}',
      if (e.scope.isNotEmpty) '范围：${e.scope}',
      if (e.summary.isNotEmpty) '摘要：${e.summary}',
      if (e.actions.isNotEmpty) '变更：${e.actions}',
      if (e.aiBasis.isNotEmpty) 'AI 依据：${e.aiBasis}',
      if (e.todo.isNotEmpty) '待办：${e.todo}',
    ];
    return Container(
      key: ValueKey('audit-entry-${e.id}'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (e.module.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    e.module,
                    style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant),
                  ),
                ),
              Expanded(
                child: Text(
                  e.at.isEmpty ? (e.id.isEmpty ? '记录' : e.id) : e.at,
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  e.resultLabel,
                  key: ValueKey('audit-result-${e.id}'),
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: color),
                ),
              ),
            ],
          ),
          if (lines.isNotEmpty) ...[
            const SizedBox(height: 4),
            for (final line in lines)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  line,
                  style: TextStyle(fontSize: 12, height: 1.4, color: cs.onSurfaceVariant),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
