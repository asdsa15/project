// §10.2 S1–S4 来源管理页：信息源注册表、垂类适配器、集成状态、今日资讯核验与授权导入。
//
// 权限：
//   - 管理员（state.isAdmin 或构造参数 isAdmin=true）可新增/编辑/试抓/启停/调优先级/
//     删除/导入；写操作走 /api/admin/sources*。
//   - 非管理员只读：调用成员接口 GET /api/sources（仅启用且未过期来源 + 垂类 + 集成），
//     页面显示只读说明，不展示任何写操作按钮。
//   - 旧服务端返回 404 时显示空态「服务端尚未提供来源管理接口」，不崩溃。
//   - 管理员接口 404/403 时自动退回成员只读视图并在页面提示。
//
// 其他：
//   - 全部保存操作只写入注册表，不自动联网试抓（“保存但不联网”）；试抓/刷新需手动点击。
//   - 集成（Miniflux/FreshRSS/Folo）凭据由服务端环境变量维护，客户端不上传令牌。
//   - 「资讯与来源核验」只展示服务端简报字段：未核实/已过期条目不显示「可领取」。

import 'dart:async';
import 'dart:convert';

// 与项目其余页面保持一致使用 flutter/material；Flutter 3.50 的迁移提示不影响构建。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../../services/api_client.dart' show ApiException;
import '../../services/app_state.dart';
import '../../services/source_registry_service.dart';
import '../../theme/tokens.dart';
import '../../widgets/common/common.dart';

class SourcesManagementPage extends StatefulWidget {
  const SourcesManagementPage({
    super.key,
    this.state,
    this.service,
    this.isAdmin,
    this.baseUrl,
    this.apiKey,
    this.httpClient,
  });

  /// 通常由 GlobalSearchPage / 设置搜索页传入，用于取 baseUrl / apiKey / isAdmin。
  final AppState? state;

  /// 测试/复用注入。
  final SourceRegistryService? service;

  /// 测试/预览：显式指定管理员身份；缺省取 `state?.isAdmin`。
  final bool? isAdmin;

  final String? baseUrl;
  final String? apiKey;
  final http.Client? httpClient;

  @override
  State<SourcesManagementPage> createState() => _SourcesManagementPageState();
}

class _SourcesManagementPageState extends State<SourcesManagementPage> {
  late SourceRegistryService _service;
  bool _ownsService = false;
  bool _admin = false;
  bool _readOnlyFallback = false;

  bool _loading = true;
  bool _refreshing = false;
  bool _unavailable = false;
  String? _loadError;

  List<SourceEntry> _sources = const <SourceEntry>[];
  List<VerticalSourceMeta> _vertical = const <VerticalSourceMeta>[];
  List<IntegrationStatus> _integrations = const <IntegrationStatus>[];

  BriefingVerificationFeed? _briefingFeed;
  bool _briefingLoading = true;
  String? _briefingError;

  String? _kindFilter;
  bool _failedOnly = false;
  final Set<String> _busyIds = <String>{};

  bool get _canWrite => _admin && !_readOnlyFallback && !_unavailable;

  @override
  void initState() {
    super.initState();
    _admin =
        widget.isAdmin ??
        widget.state?.isAdmin ??
        AppState.activeInstance?.isAdmin ??
        false;
    final injected = widget.service;
    if (injected != null) {
      _service = injected;
      _ownsService = false;
      unawaited(_loadAll());
      return;
    }
    final base = widget.baseUrl ?? widget.state?.client.baseUrl;
    final key = widget.apiKey ?? widget.state?.client.apiKey;
    if ((base != null && base.trim().isNotEmpty) || widget.state != null) {
      _service = SourceRegistryService(
        baseUrl: base ?? '',
        apiKey: key ?? '',
        httpClient: widget.httpClient,
      );
      _ownsService = true;
      unawaited(_loadAll());
      return;
    }
    unawaited(_initFromPrefs());
  }

  Future<void> _initFromPrefs() async {
    final service = await SourceRegistryService.fromPrefs(
      httpClient: widget.httpClient,
    );
    if (!mounted) return;
    _service = service;
    _ownsService = true;
    await _loadAll();
  }

  @override
  void dispose() {
    if (_ownsService) {
      // http.Client 由 widget.httpClient 注入或内部创建；不强制关闭注入客户端。
    }
    super.dispose();
  }

  Future<void> _loadAll() async {
    await Future.wait<void>(<Future<void>>[_load(), _loadBriefing()]);
  }

  Future<void> _load({bool silent = false}) async {
    if (!mounted) return;
    setState(() {
      _readOnlyFallback = false;
      if (silent) {
        _refreshing = true;
      } else {
        _loading = true;
        _unavailable = false;
        _loadError = null;
      }
    });
    try {
      SourceRegistrySnapshot snap;
      var fallback = false;
      if (_admin) {
        try {
          snap = await _service.fetchAdminSources(includeDisabled: true);
        } on ApiException catch (e) {
          if (e.statusCode == 404 || e.statusCode == 403) {
            fallback = true;
            snap = await _service.fetchMemberSources();
          } else {
            rethrow;
          }
        }
      } else {
        snap = await _service.fetchMemberSources();
      }
      var vertical = snap.vertical;
      if (snap.fromAdminApi && vertical.isEmpty) {
        try {
          vertical = await _service.fetchVerticalSources();
        } catch (_) {
          vertical = const <VerticalSourceMeta>[];
        }
      }
      if (!mounted) return;
      setState(() {
        _sources = snap.sources;
        _vertical = vertical;
        _integrations = snap.integrations;
        _readOnlyFallback = fallback;
        _loading = false;
        _refreshing = false;
        _unavailable = false;
        _loadError = null;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        if (e.statusCode == 404) {
          _unavailable = true;
          _loadError = null;
        } else if (e.statusCode == 403) {
          _loadError = '没有权限查看来源管理（仅管理员可访问）';
        } else {
          _loadError = e.message.isEmpty ? '加载来源失败，请稍后重试' : e.message;
        }
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        _loadError = '加载来源失败，请稍后重试';
      });
    }
  }

  Future<void> _loadBriefing() async {
    try {
      final feed = await _service.fetchTodayBriefing();
      if (!mounted) return;
      setState(() {
        _briefingFeed = feed;
        _briefingLoading = false;
        _briefingError = null;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _briefingLoading = false;
        _briefingError = e.statusCode == 404
            ? '服务端尚未提供简报接口'
            : (e.message.isEmpty ? '简报加载失败' : e.message);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _briefingLoading = false;
        _briefingError = '简报加载失败';
      });
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  void _replaceSource(SourceEntry updated) {
    setState(() {
      _sources = _sources
          .map((s) => s.id == updated.id ? updated : s)
          .toList(growable: false);
    });
  }

  // ---------------- 操作：试抓 / 启停 / 优先级 / 删除 ----------------

  Future<void> _testSource(SourceEntry entry) async {
    if (_busyIds.contains(entry.id)) return;
    setState(() => _busyIds.add(entry.id));
    try {
      final result = await _service.testSource(entry.id);
      if (!mounted) return;
      setState(() {
        _busyIds.remove(entry.id);
        if (result.source != null) {
          _sources = _sources
              .map((s) => s.id == entry.id ? result.source! : s)
              .toList(growable: false);
        }
      });
      await _showTestResultDialog(entry, result);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack(e.message.isEmpty ? '试抓失败' : e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack('试抓失败，请稍后重试');
    }
  }

  Future<void> _showTestResultDialog(
    SourceEntry entry,
    SourceTestResult result,
  ) async {
    final cs = Theme.of(context).colorScheme;
    final headline = result.ok
        ? '试抓成功'
        : (result.skipped ? '已跳过' : '试抓失败');
    final detail = <String>[
      '状态：${_fetchStatusLabel(result.status)}',
      '条目：${result.items.isNotEmpty ? result.items.length : result.sample.length} 条',
      if (result.elapsedMs > 0) '耗时：${result.elapsedMs} ms',
      if (result.fromCache) '来自缓存${result.stale ? '（可能过期）' : ''}',
      if (result.stale && !result.fromCache) '数据可能过期',
      if ((result.error ?? '').isNotEmpty) '错误：${result.error}',
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('source-test-result-dialog'),
        title: Text('试抓结果 · ${entry.name}'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '$headline · ${entry.name}',
                  key: const ValueKey('source-test-result-summary'),
                  style: Theme.of(ctx).textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: result.ok ? cs.primary : cs.error,
                  ),
                ),
                const SizedBox(height: 8),
                for (final line in detail)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      line,
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                  ),
                if (result.sample.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    '样例条目：',
                    style: Theme.of(ctx).textTheme.labelMedium,
                  ),
                  for (final item in result.sample.take(3))
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '· ${item.title}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('source-test-result-close'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  String _fetchStatusLabel(String status) {
    switch (status.trim()) {
      case 'ok':
        return '成功';
      case 'failed':
        return '抓取失败';
      case 'skipped':
        return '已跳过';
      case 'disabled':
        return '来源已停用';
      default:
        return status.trim().isEmpty ? '未知' : status.trim();
    }
  }

  Future<void> _toggleSource(SourceEntry entry) async {
    if (_busyIds.contains(entry.id)) return;
    setState(() => _busyIds.add(entry.id));
    try {
      final updated = await _service.setSourceEnabled(
        entry.id,
        !entry.enabled,
      );
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _replaceSource(updated);
      _showSnack(updated.enabled ? '已启用「${entry.name}」' : '已停用「${entry.name}」');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack(e.message.isEmpty ? '操作失败' : e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack('操作失败，请稍后重试');
    }
  }

  Future<void> _movePriority(SourceEntry entry, {required bool up}) async {
    if (_busyIds.contains(entry.id)) return;
    final ordered = List<SourceEntry>.from(_sources)
      ..sort((a, b) {
        final p = b.priority.compareTo(a.priority);
        return p != 0 ? p : a.name.compareTo(b.name);
      });
    final idx = ordered.indexWhere((s) => s.id == entry.id);
    if (idx < 0) return;
    final targetIdx = up ? idx - 1 : idx + 1;
    if (targetIdx < 0 || targetIdx >= ordered.length) return;
    final other = ordered[targetIdx];
    var next = up
        ? (other.priority >= entry.priority
              ? other.priority + 1
              : entry.priority + 1)
        : (other.priority <= entry.priority
              ? other.priority - 1
              : entry.priority - 1);
    next = next.clamp(-1000, 1000);
    if (next == entry.priority) return;
    setState(() => _busyIds.add(entry.id));
    try {
      final updated = await _service.updateSource(entry.id, <String, dynamic>{
        'priority': next,
      });
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _replaceSource(updated);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack(e.message.isEmpty ? '调整优先级失败' : e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove(entry.id));
      _showSnack('调整优先级失败，请稍后重试');
    }
  }

  Future<void> _deleteSource(SourceEntry entry) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('source-delete-dialog'),
        title: const Text('删除来源？'),
        content: Text(
          '将从注册表移除「${entry.name}」，之后不再参与抓取与简报（服务端软删除，历史内容保留）。',
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('source-delete-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('source-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _service.deleteSource(entry.id);
      if (!mounted) return;
      setState(() {
        _sources = _sources
            .where((s) => s.id != entry.id)
            .toList(growable: false);
      });
      _showSnack('已删除「${entry.name}」');
    } on ApiException catch (e) {
      _showSnack(e.message.isEmpty ? '删除失败' : e.message);
    } catch (_) {
      _showSnack('删除失败，请稍后重试');
    }
  }

  Future<void> _testVertical(VerticalSourceMeta meta) async {
    if (_busyIds.contains('vertical:${meta.id}')) return;
    setState(() => _busyIds.add('vertical:${meta.id}'));
    try {
      final res = await _service.testVerticalSource(meta.id);
      if (!mounted) return;
      setState(() => _busyIds.remove('vertical:${meta.id}'));
      final lines = <String>[
        '状态：${verticalStatusLabel(res.status)}',
        '核实：${verticalVerificationLabel(res.verificationStatus)}',
        if (res.note.isNotEmpty) res.note,
        if ((res.error ?? '').isNotEmpty) '错误：${res.error}',
        for (final item in res.items.take(5))
          '· ${item['title']}：${item['value']}',
      ];
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const ValueKey('vertical-test-result-dialog'),
          title: Text('垂类检查 · ${meta.name}'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              for (final line in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    line,
                    style: Theme.of(ctx).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _busyIds.remove('vertical:${meta.id}'));
      _showSnack(e.message.isEmpty ? '垂类检查失败' : e.message);
    } catch (_) {
      if (!mounted) return;
      setState(() => _busyIds.remove('vertical:${meta.id}'));
      _showSnack('垂类检查失败，请稍后重试');
    }
  }

  // ---------------- 对话框：新增 / 编辑 ----------------

  Future<void> _openEditor([SourceEntry? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final urlCtrl = TextEditingController(text: existing?.url ?? '');
    final categoryCtrl = TextEditingController(text: existing?.category ?? '');
    final priorityCtrl = TextEditingController(
      text: (existing?.priority ?? 0).toString(),
    );
    final refreshCtrl = TextEditingController(
      text: (existing?.refreshIntervalMin ?? 60).toString(),
    );
    final cacheCtrl = TextEditingController(
      text: (existing?.cacheTtlMin ?? 30).toString(),
    );
    final costCtrl = TextEditingController(text: existing?.costNote ?? '');
    final expireCtrl = TextEditingController(text: existing?.expireAt ?? '');

    var kind = kSourceKinds.contains(existing?.kind)
        ? existing!.kind
        : 'rss';
    var enabled = existing?.enabled ?? true;
    var requiresAuth = existing?.requiresAuth ?? false;
    String? error;
    var saving = false;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> submit() async {
            final name = nameCtrl.text.trim();
            if (name.isEmpty) {
              setDialogState(() => error = '请填写来源名称');
              return;
            }
            final expire = expireCtrl.text.trim();
            if (expire.isNotEmpty &&
                !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(expire)) {
              setDialogState(() => error = '到期日期格式需为 YYYY-MM-DD');
              return;
            }
            setDialogState(() {
              saving = true;
              error = null;
            });
            final draft = SourceDraft(
              kind: kind,
              name: name,
              url: urlCtrl.text,
              category: categoryCtrl.text,
              enabled: enabled,
              priority:
                  int.tryParse(priorityCtrl.text.trim()) ??
                  (existing?.priority ?? 0),
              refreshIntervalMin:
                  int.tryParse(refreshCtrl.text.trim()) ??
                  (existing?.refreshIntervalMin ?? 60),
              cacheTtlMin:
                  int.tryParse(cacheCtrl.text.trim()) ??
                  (existing?.cacheTtlMin ?? 30),
              requiresAuth: requiresAuth,
              costNote: costCtrl.text,
              expireAt: expire,
            );
            try {
              if (existing == null) {
                await _service.createSource(draft);
              } else {
                await _service.updateSource(existing.id, draft.toJson());
              }
              if (!ctx.mounted) return;
              Navigator.of(ctx).pop(true);
            } on ApiException catch (e) {
              if (!ctx.mounted) return;
              setDialogState(() {
                saving = false;
                error = e.code == 'duplicate_source'
                    ? '相同 URL 的来源已存在'
                    : (e.message.isEmpty ? '保存失败，请稍后重试' : e.message);
              });
            } catch (_) {
              if (!ctx.mounted) return;
              setDialogState(() {
                saving = false;
                error = '保存失败，请稍后重试';
              });
            }
          }

          Widget field(
            String label,
            TextEditingController ctrl,
            String keyName, {
            String? hint,
            TextInputType? keyboardType,
          }) {
            return Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: TextField(
                key: ValueKey(keyName),
                controller: ctrl,
                keyboardType: keyboardType,
                enabled: !saving,
                decoration: InputDecoration(
                  labelText: label,
                  hintText: hint,
                  isDense: true,
                ),
              ),
            );
          }

          return AlertDialog(
            key: const ValueKey('source-editor-dialog'),
            title: Text(existing == null ? '新增来源' : '编辑来源'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    DropdownButtonFormField<String>(
                      key: const ValueKey('source-form-kind'),
                      initialValue: kind,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '类型',
                        isDense: true,
                      ),
                      items: <DropdownMenuItem<String>>[
                        for (final k in kSourceKinds)
                          DropdownMenuItem<String>(
                            value: k,
                            child: Text(sourceKindLabel(k)),
                          ),
                      ],
                      onChanged: saving
                          ? null
                          : (v) => setDialogState(() => kind = v ?? kind),
                    ),
                    const SizedBox(height: 10),
                    field('名称 *', nameCtrl, 'source-form-name'),
                    field(
                      'URL',
                      urlCtrl,
                      'source-form-url',
                      hint: 'https://example.com/feed.xml',
                    ),
                    field(
                      '分类',
                      categoryCtrl,
                      'source-form-category',
                      hint: '如 ai / news / deals',
                    ),
                    field(
                      '优先级（越大越靠前）',
                      priorityCtrl,
                      'source-form-priority',
                      keyboardType: TextInputType.number,
                    ),
                    field(
                      '刷新间隔（分钟）',
                      refreshCtrl,
                      'source-form-refresh',
                      keyboardType: TextInputType.number,
                    ),
                    field(
                      '缓存有效期（分钟）',
                      cacheCtrl,
                      'source-form-cache',
                      keyboardType: TextInputType.number,
                    ),
                    field(
                      '费用/授权说明',
                      costCtrl,
                      'source-form-cost',
                      hint: '如 免费公网 / 需个人 API Key',
                    ),
                    field(
                      '到期日期（YYYY-MM-DD，可空）',
                      expireCtrl,
                      'source-form-expire',
                      hint: '2026-12-31',
                    ),
                    SwitchListTile(
                      key: const ValueKey('source-form-enabled'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('启用'),
                      subtitle: const Text('停用后不参与抓取与简报，保留配置'),
                      value: enabled,
                      onChanged: saving
                          ? null
                          : (v) => setDialogState(() => enabled = v),
                    ),
                    SwitchListTile(
                      key: const ValueKey('source-form-requires-auth'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('需要授权'),
                      subtitle: const Text('标注该来源需账号/密钥，仅在界面提示'),
                      value: requiresAuth,
                      onChanged: saving
                          ? null
                          : (v) => setDialogState(() => requiresAuth = v),
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          error!,
                          key: const ValueKey('source-form-error'),
                          style: TextStyle(
                            color: Theme.of(ctx).colorScheme.error,
                            fontSize: 12,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                key: const ValueKey('source-form-cancel'),
                onPressed: saving ? null : () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const ValueKey('source-form-save'),
                onPressed: saving ? null : submit,
                child: Text(saving ? '保存中…' : '保存'),
              ),
            ],
          );
        },
      ),
    );


    if (saved == true && mounted) {
      _showSnack(existing == null ? '已新增来源（未自动联网试抓）' : '已保存来源（未自动联网试抓）');
      await _load(silent: true);
    }
  }

  // ---------------- 对话框：导入 OPML / JSON ----------------

  Future<void> _openImportDialog() async {
    final textCtrl = TextEditingController();
    var defaultKind = 'rss';
    var busy = false;
    String? error;
    SourceImportResult? result;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> run({required bool dryRun}) async {
            final raw = textCtrl.text.trim();
            if (raw.isEmpty) {
              setDialogState(() {
                error = '请粘贴 OPML 或 JSON 来源列表';
                result = null;
              });
              return;
            }
            String? opml;
            List<Map<String, dynamic>>? sources;
            if (raw.startsWith('<')) {
              opml = raw;
            } else {
              dynamic decoded;
              try {
                decoded = jsonDecode(raw);
              } catch (_) {
                setDialogState(() {
                  error = '无法解析 JSON：请粘贴 OPML 或 JSON 来源数组';
                  result = null;
                });
                return;
              }
              List<dynamic>? list;
              if (decoded is List) {
                list = decoded;
              } else if (decoded is Map && decoded['sources'] is List) {
                list = decoded['sources'] as List;
              }
              if (list == null) {
                setDialogState(() {
                  error = 'JSON 需为来源数组，或包含 sources 数组的对象';
                  result = null;
                });
                return;
              }
              final parsed = <Map<String, dynamic>>[];
              for (final entry in list) {
                if (entry is Map) {
                  final m = entry.map(
                    (k, v) => MapEntry(k.toString(), v),
                  );
                  final url = (m['url'] ?? m['xmlUrl'] ?? '')
                      .toString()
                      .trim();
                  final name = (m['name'] ?? m['title'] ?? url)
                      .toString()
                      .trim();
                  if (url.isEmpty) {
                    parsed.add(<String, dynamic>{
                      'name': name.isEmpty ? url : name,
                      'url': url,
                    });
                    continue;
                  }
                  parsed.add(<String, dynamic>{
                    'name': name.isEmpty ? url : name,
                    'url': url,
                    if (m['category'] != null) 'category': m['category'],
                  });
                }
              }
              if (parsed.isEmpty) {
                setDialogState(() {
                  error = 'JSON 中没有可导入的来源条目';
                  result = null;
                });
                return;
              }
              sources = parsed;
            }
            setDialogState(() {
              busy = true;
              error = null;
            });
            try {
              final res = await _service.importSources(
                opml: opml,
                sources: sources,
                dryRun: dryRun,
                defaultKind: defaultKind,
              );
              if (ctx.mounted) {
                setDialogState(() {
                  busy = false;
                  result = res;
                });
              }
              if (!dryRun && mounted) {
                await _load(silent: true);
              }
            } on ApiException catch (e) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = e.statusCode == 404
                    ? '服务端尚未提供来源管理接口'
                    : (e.message.isEmpty ? '导入失败' : e.message);
              });
            } catch (_) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = '导入失败，请稍后重试';
              });
            }
          }

          final res = result;
          final detailLines = <String>[];
          if (res != null) {
            for (final dup in res.duplicates.take(3)) {
              detailLines.add(
                '跳过重复：${dup.name.isEmpty ? dup.url : dup.name}（${dup.isDuplicateInPayload ? '本次重复' : '已存在'}）',
              );
            }
            for (final err in res.errors.take(3)) {
              detailLines.add(
                '错误：${err.name ?? err.url ?? '条目'}（${err.error}）',
              );
            }
          }

          return AlertDialog(
            key: const ValueKey('sources-import-dialog'),
            title: const Text('导入来源（OPML / JSON）'),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    DropdownButtonFormField<String>(
                      key: const ValueKey('sources-import-kind'),
                      initialValue: defaultKind,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '默认类型',
                        isDense: true,
                      ),
                      items: <DropdownMenuItem<String>>[
                        for (final k in kSourceKinds)
                          DropdownMenuItem<String>(
                            value: k,
                            child: Text(sourceKindLabel(k)),
                          ),
                      ],
                      onChanged: busy
                          ? null
                          : (v) =>
                                setDialogState(() => defaultKind = v ?? defaultKind),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('sources-import-text'),
                      controller: textCtrl,
                      enabled: !busy,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        hintText:
                            '粘贴 OPML 文本，或 JSON，如 [{"name":"…","url":"https://…"}]',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    if (error != null) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        error!,
                        key: const ValueKey('sources-import-error'),
                        style: TextStyle(
                          color: Theme.of(ctx).colorScheme.error,
                          fontSize: 12,
                        ),
                      ),
                    ],
                    if (res != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(
                        res.preview
                            ? '预览：可导入 ${res.acceptedCount} 条，跳过重复 ${res.skippedCount} 条，错误 ${res.errorCount} 条'
                            : '已导入 ${res.acceptedCount} 条，跳过重复 ${res.skippedCount} 条，错误 ${res.errorCount} 条',
                        key: const ValueKey('sources-import-result'),
                        style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (detailLines.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            detailLines.join('\n'),
                            key: const ValueKey('sources-import-details'),
                            style: Theme.of(ctx).textTheme.labelSmall,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                key: const ValueKey('sources-import-close'),
                onPressed: busy ? null : () => Navigator.of(ctx).pop(),
                child: const Text('关闭'),
              ),
              TextButton(
                key: const ValueKey('sources-import-preview'),
                onPressed: busy ? null : () => run(dryRun: true),
                child: const Text('预览'),
              ),
              FilledButton(
                key: const ValueKey('sources-import-confirm'),
                onPressed: busy ? null : () => run(dryRun: false),
                child: Text(busy ? '处理中…' : '导入'),
              ),
            ],
          );
        },
      ),
    );

  }

  // ---------------- 对话框：授权导入 ----------------

  Future<void> _openAuthorizedImportDialog() async {
    final textCtrl = TextEditingController();
    var kind = 'auto';
    var source = 'text';
    var busy = false;
    String? error;
    AuthorizedImportResult? preview;
    AuthorizedImportResult? applied;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> doPreview() async {
            final text = textCtrl.text.trim();
            if (text.isEmpty) {
              setDialogState(() {
                error = '请粘贴邮件/教务/车票等结构化文本';
                preview = null;
              });
              return;
            }
            setDialogState(() {
              busy = true;
              error = null;
              applied = null;
            });
            try {
              final res = await _service.previewAuthorizedImport(
                text: text,
                kind: kind,
                source: source,
              );
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                preview = res;
              });
            } on ApiException catch (e) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = e.statusCode == 404
                    ? '服务端尚未提供授权导入接口'
                    : (e.message.isEmpty ? '预览失败' : e.message);
              });
            } catch (_) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = '预览失败，请稍后重试';
              });
            }
          }

          Future<void> doConfirm() async {
            final text = textCtrl.text.trim();
            if (text.isEmpty) {
              setDialogState(() {
                error = '请先粘贴文本并预览';
                return;
              });
            }
            setDialogState(() {
              busy = true;
              error = null;
            });
            try {
              final res = await _service.confirmAuthorizedImport(
                text: text,
                kind: kind,
                source: source,
                items: preview?.rawItems,
              );
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                applied = res;
              });
            } on ApiException catch (e) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = e.statusCode == 404
                    ? '服务端尚未提供授权导入接口'
                    : (e.message.isEmpty ? '确认导入失败' : e.message);
              });
            } catch (_) {
              if (!ctx.mounted) return;
              setDialogState(() {
                busy = false;
                error = '确认导入失败，请稍后重试';
              });
            }
          }

          final p = preview;
          final a = applied;
          final lines = <String>[];
          if (p != null) {
            for (final w in p.warnings) {
              lines.add('提示：$w');
            }
            for (final item in p.items.take(8)) {
              lines.add(
                '· ${item.previewText.isEmpty ? authorizedImportTargetLabel(item.target) : item.previewText}'
                '（${authorizedImportTargetLabel(item.target)} · '
                '${item.duplicate ? '重复跳过' : (item.verified ? '已核实' : '未核实')}）',
              );
            }
          }
          if (a != null) {
            for (final w in a.warnings) {
              lines.add('提示：$w');
            }
            for (final err in a.errors.take(3)) {
              lines.add(err);
            }
          }

          return AlertDialog(
            key: const ValueKey('authorized-import-dialog'),
            title: const Text('授权导入（校园 / 教务 / 车票）'),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    const Text(
                      '仅解析你主动粘贴的邮件/文本；先预览，确认后才写入行程/课程/考试/待办，重复项自动跳过。',
                      style: TextStyle(fontSize: 12, height: 1.45),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            key: const ValueKey('authorized-import-kind'),
                            initialValue: kind,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: '类型',
                              isDense: true,
                            ),
                            items: <DropdownMenuItem<String>>[
                              for (final e in kAuthorizedImportKindLabels.entries)
                                DropdownMenuItem<String>(
                                  value: e.key,
                                  child: Text(e.value),
                                ),
                            ],
                            onChanged: busy
                                ? null
                                : (v) => setDialogState(() => kind = v ?? kind),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            key: const ValueKey('authorized-import-source'),
                            initialValue: source,
                            isExpanded: true,
                            decoration: const InputDecoration(
                              labelText: '来源',
                              isDense: true,
                            ),
                            items: <DropdownMenuItem<String>>[
                              for (final e
                                  in kAuthorizedImportSourceLabels.entries)
                                DropdownMenuItem<String>(
                                  value: e.key,
                                  child: Text(e.value),
                                ),
                            ],
                            onChanged: busy
                                ? null
                                : (v) => setDialogState(
                                    () => source = v ?? source,
                                  ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('authorized-import-text'),
                      controller: textCtrl,
                      enabled: !busy,
                      maxLines: 5,
                      decoration: const InputDecoration(
                        hintText: '粘贴车票短信、教务通知、课程表或考试安排文本…',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    if (error != null) ...<Widget>[
                      const SizedBox(height: 8),
                      Text(
                        error!,
                        key: const ValueKey('authorized-import-error'),
                        style: TextStyle(
                          color: Theme.of(ctx).colorScheme.error,
                          fontSize: 12,
                        ),
                      ),
                    ],
                    if (p != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(
                        '预览：识别 ${p.items.length} 条（确认后才会写入）',
                        key: const ValueKey('authorized-import-result'),
                        style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (a != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(
                        '已写入 ${a.created} 条，跳过重复 ${a.duplicates} 条，失败 ${a.errors.length} 条',
                        key: const ValueKey('authorized-import-result-applied'),
                        style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                    if (lines.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          lines.join('\n'),
                          key: const ValueKey('authorized-import-details'),
                          style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                            height: 1.45,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                key: const ValueKey('authorized-import-close'),
                onPressed: busy ? null : () => Navigator.of(ctx).pop(),
                child: const Text('关闭'),
              ),
              TextButton(
                key: const ValueKey('authorized-import-preview'),
                onPressed: busy ? null : doPreview,
                child: const Text('预览'),
              ),
              FilledButton(
                key: const ValueKey('authorized-import-confirm'),
                onPressed: busy ? null : doConfirm,
                child: Text(busy ? '处理中…' : '确认导入'),
              ),
            ],
          );
        },
      ),
    );

  }

  // ---------------- 页面构建 ----------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('来源管理'),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('sources-refresh'),
            tooltip: '刷新',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () {
              unawaited(_load(silent: true));
              unawaited(_loadBriefing());
            },
          ),
        ],
      ),
      body: SafeArea(top: false, child: _buildBody()),
    );
  }

  Widget _buildBody() {
    final theme = Theme.of(context);
    if (_loading) {
      return const Center(
        key: ValueKey('sources-loading'),
        child: CircularProgressIndicator(strokeWidth: 2.6),
      );
    }
    if (_unavailable) {
      return ListView(
        padding: const EdgeInsets.all(kGapPage),
        children: <Widget>[
          AppCard(
            key: const ValueKey('sources-unavailable'),
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(Icons.cloud_off_rounded, color: theme.colorScheme.primary),
                    const SizedBox(width: 8),
                    Text(
                      '服务端尚未提供来源管理接口',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '当前连接的服务端版本较旧，来源注册表、垂类适配器与授权导入不可用；本地记录搜索不受影响。升级服务端后下拉或点击刷新重试。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton.icon(
                    key: const ValueKey('sources-retry'),
                    onPressed: () => unawaited(_loadAll()),
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试'),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }

    final children = <Widget>[];
    if (_refreshing) {
      children.add(
        const Padding(
          padding: EdgeInsets.only(bottom: kGapItem),
          child: LinearProgressIndicator(minHeight: 2),
        ),
      );
    }
    if (_loadError != null && _sources.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('sources-error'),
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '来源加载失败',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _loadError!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  key: const ValueKey('sources-retry'),
                  onPressed: () => unawaited(_loadAll()),
                  icon: const Icon(Icons.refresh),
                  label: const Text('重试'),
                ),
              ),
            ],
          ),
        ),
      );
      return ListView(
        padding: const EdgeInsets.all(kGapPage),
        children: children,
      );
    }

    if (_loadError != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: kGapItem),
          child: Text(
            _loadError!,
            style: TextStyle(color: theme.colorScheme.error, fontSize: 12),
          ),
        ),
      );
    }
    children.add(_buildPermissionNote(theme));
    children.add(const SizedBox(height: kGapCard));
    children.addAll(_buildSourcesSection(theme));
    children.add(const SizedBox(height: kGapCard));
    children.addAll(_buildVerticalSection(theme));
    children.add(const SizedBox(height: kGapCard));
    children.addAll(_buildIntegrationsSection(theme));
    children.add(const SizedBox(height: kGapCard));
    children.addAll(_buildNewsSection(theme));
    children.add(const SizedBox(height: kGapCard));
    children.addAll(_buildAuthorizedImportSection(theme));
    children.add(const SizedBox(height: 32));

    return ListView(
      key: const ValueKey('sources-list'),
      padding: const EdgeInsets.fromLTRB(kGapPage, kGapItem, kGapPage, kGapPage),
      children: children,
    );
  }

  Widget _buildPermissionNote(ThemeData theme) {
    final cs = theme.colorScheme;
    final text = _canWrite
        ? '管理员视图：新增、编辑、试抓、启停与导入只保存到服务端注册表；「保存」不会自动联网试抓。停用来源不影响本地记录搜索。'
        : (_admin
              ? '管理员接口不可用（已退回只读视图）：当前只展示已启用来源，无法新增或编辑。'
              : '当前为只读视图：仅管理员可以新增、编辑、启停或导入来源。');
    return AppCard(
      key: ValueKey(_canWrite ? 'sources-admin-note' : 'sources-readonly-note'),
      padding: const EdgeInsets.all(kGapCard),
      color: cs.primary.withValues(alpha: 0.06),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            _canWrite ? Icons.admin_panel_settings_outlined : Icons.visibility_outlined,
            size: 18,
            color: cs.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(height: 1.45),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildSourcesSection(ThemeData theme) {
    final cs = theme.colorScheme;
    final kindsPresent = _sources.map((s) => s.kind).toSet();
    final orderedKinds = <String>[
      for (final k in kSourceKinds)
        if (kindsPresent.contains(k)) k,
      ...kindsPresent.where((k) => !kSourceKinds.contains(k)),
    ];
    var visible = _sources
        .where((s) => _kindFilter == null || s.kind == _kindFilter)
        .toList();
    if (_failedOnly) {
      visible = visible.where((s) => s.isFailed || !s.enabled || s.isExpired).toList();
    }
    visible.sort((a, b) {
      final p = b.priority.compareTo(a.priority);
      return p != 0 ? p : a.name.compareTo(b.name);
    });

    final children = <Widget>[
      AppSectionTitle(
        '信息源（${_sources.length}）',
        trailing: _canWrite
            ? Wrap(
                spacing: 4,
                children: <Widget>[
                  TextButton.icon(
                    key: const ValueKey('sources-import-open'),
                    onPressed: _openImportDialog,
                    icon: const Icon(Icons.file_upload_outlined, size: 18),
                    label: const Text('导入'),
                  ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('sources-add'),
                    onPressed: () => _openEditor(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新增'),
                  ),
                ],
              )
            : null,
      ),
      if (orderedKinds.isNotEmpty || _kindFilter != null)
        SizedBox(
          height: 42,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.zero,
            children: <Widget>[
              _filterChip(
                key: const ValueKey('sources-kind-filter-all'),
                label: '全部类型',
                selected: _kindFilter == null,
                onTap: () => setState(() => _kindFilter = null),
              ),
              for (final k in orderedKinds)
                _filterChip(
                  key: ValueKey('sources-kind-filter-$k'),
                  label: sourceKindLabel(k),
                  selected: _kindFilter == k,
                  onTap: () => setState(() => _kindFilter = k),
                ),
              Padding(
                padding: const EdgeInsets.only(right: kGapItem),
                child: FilterChip(
                  key: const ValueKey('sources-filter-failed'),
                  label: const Text('仅看失败/停用/过期'),
                  selected: _failedOnly,
                  onSelected: (v) => setState(() => _failedOnly = v),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
        ),
      const SizedBox(height: 6),
    ];

    if (_sources.isEmpty) {
      children.add(
        AppCard(
          key: const ValueKey('sources-empty'),
          padding: const EdgeInsets.all(kGapCard),
          child: AppEmptyState(
            compact: true,
            icon: Icons.rss_feed_outlined,
            title: _canWrite ? '还没有信息源' : '暂无启用的信息源',
            message: _canWrite
                ? '点击「新增」添加 RSS / RSSHub / SearXNG / 优惠订阅等来源，或「导入」OPML/JSON。'
                : '管理员启用来源后会显示在这里。',
          ),
        ),
      );
      return children;
    }

    if (visible.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            '当前筛选条件下没有来源',
            key: const ValueKey('sources-filter-empty'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      );
      return children;
    }

    for (final kind in orderedKinds) {
      final group = visible.where((s) => s.kind == kind).toList();
      if (group.isEmpty) continue;
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(2, 8, 2, 6),
          child: Text(
            '${sourceKindLabel(kind)}（${group.length}）',
            style: theme.textTheme.labelMedium?.copyWith(
              color: cs.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
      for (final entry in group) {
        children.add(_buildSourceCard(entry, theme));
      }
    }
    return children;
  }

  Widget _filterChip({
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

  Widget _tag(String label, {Color? color, Key? key}) {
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

  Widget _buildSourceCard(SourceEntry entry, ThemeData theme) {
    final cs = theme.colorScheme;
    final busy = _busyIds.contains(entry.id);
    final lines = <String>[
      '优先级 ${entry.priority} · 刷新间隔 ${entry.refreshIntervalMin} 分钟 · 缓存 ${entry.cacheTtlMin} 分钟',
      if (entry.lastFetchAt != null || entry.lastStatus != null)
        '上次抓取：${entry.lastFetchAt ?? '未记录'}'
            '${entry.lastStatus != null ? ' · ${_fetchStatusLabel(entry.lastStatus!)}' : ''}',
      if (entry.lastItemCount > 0) '最近条目数：${entry.lastItemCount}',
      if (entry.consecutiveFailures > 0)
        '连续失败：${entry.consecutiveFailures} 次',
      if ((entry.costNote ?? '').isNotEmpty) '费用/授权：${entry.costNote}',
      if (entry.expireAt != null) '到期日期：${entry.expireAt}',
      if ((entry.category ?? '').isNotEmpty) '分类：${entry.category}',
    ];

    return AppCard(
      key: ValueKey('source-card-${entry.id}'),
      padding: const EdgeInsets.all(kGapCard),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  entry.name.isEmpty ? '（未命名来源）' : entry.name,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (entry.enabled)
                _tag('启用', color: cs.primary)
              else
                _tag('停用', color: cs.onSurfaceVariant),
              if (entry.isExpired) ...<Widget>[
                const SizedBox(width: 4),
                _tag('已过期', color: cs.error),
              ],
              if (entry.requiresAuth) ...<Widget>[
                const SizedBox(width: 4),
                _tag('需授权', color: cs.tertiary),
              ],
              if (entry.isFailed) ...<Widget>[
                const SizedBox(width: 4),
                _tag('抓取失败', color: cs.error),
              ],
            ],
          ),
          if ((entry.url ?? '').isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              entry.url!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 6),
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Text(
                line,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          if ((entry.lastError ?? '').isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 2),
              child: Text(
                '错误：${entry.lastError}',
                key: ValueKey('source-error-${entry.id}'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.error,
                  height: 1.4,
                ),
              ),
            ),
          if (_canWrite) ...<Widget>[
            const SizedBox(height: 6),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: <Widget>[
                TextButton(
                  key: ValueKey('source-test-${entry.id}'),
                  onPressed: busy ? null : () => _testSource(entry),
                  child: Text(busy ? '处理中…' : '试抓'),
                ),
                TextButton(
                  key: ValueKey('source-edit-${entry.id}'),
                  onPressed: busy ? null : () => _openEditor(entry),
                  child: const Text('编辑'),
                ),
                TextButton(
                  key: ValueKey('source-toggle-${entry.id}'),
                  onPressed: busy ? null : () => _toggleSource(entry),
                  child: Text(entry.enabled ? '停用' : '启用'),
                ),
                TextButton(
                  key: ValueKey('source-up-${entry.id}'),
                  onPressed: busy
                      ? null
                      : () => _movePriority(entry, up: true),
                  child: const Text('上移'),
                ),
                TextButton(
                  key: ValueKey('source-down-${entry.id}'),
                  onPressed: busy
                      ? null
                      : () => _movePriority(entry, up: false),
                  child: const Text('下移'),
                ),
                TextButton(
                  key: ValueKey('source-delete-${entry.id}'),
                  onPressed: busy ? null : () => _deleteSource(entry),
                  child: Text(
                    '删除',
                    style: TextStyle(color: cs.error),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildVerticalSection(ThemeData theme) {
    final cs = theme.colorScheme;
    final children = <Widget>[
      AppSectionTitle('垂类适配器（${_vertical.length}）'),
    ];
    if (_vertical.isEmpty) {
      children.add(
        Text(
          '暂未获取到垂类来源信息。',
          key: const ValueKey('vertical-empty'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      );
      return children;
    }
    for (final meta in _vertical) {
      final manual = meta.manualOnly;
      final statusColor = meta.verificationStatus == 'verified'
          ? cs.primary
          : (manual ? cs.error : cs.tertiary);
      final busy = _busyIds.contains('vertical:${meta.id}');
      children.add(
        AppCard(
          key: ValueKey('vertical-card-${meta.id}'),
          padding: const EdgeInsets.all(kGapCard),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      meta.name.isEmpty ? meta.id : meta.name,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _tag(
                    key: ValueKey('vertical-verification-${meta.id}'),
                    meta.manualOnly
                        ? '未授权 · 仅手工记录'
                        : verticalVerificationLabel(meta.verificationStatus),
                    color: statusColor,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '访问方式：${verticalAuthorizationLabel(meta.authorization)} · 状态：${verticalStatusLabel(meta.status)}'
                '${meta.configured ? ' · 已配置' : ' · 未配置'}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
              if (meta.provider.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '提供方：${meta.provider}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '更新频率：${meta.refreshIntervalMin > 0 ? '${meta.refreshIntervalMin} 分钟' : '手动'}'
                  ' · 缓存：${meta.cacheTtlMin > 0 ? '${meta.cacheTtlMin} 分钟' : '无'}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
              if (meta.costNote.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '费用/授权：${meta.costNote}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              if (meta.expirePolicy.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '失效提示：${meta.expirePolicy}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              if (meta.note.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    meta.note,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              if (manual)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '未授权来源不提供自动抓取，仅支持手工记录或授权导入，界面不展示编造数据。',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.error,
                      height: 1.4,
                    ),
                  ),
                ),
              if (_canWrite) ...<Widget>[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    key: ValueKey('vertical-test-${meta.id}'),
                    onPressed: busy ? null : () => _testVertical(meta),
                    child: Text(busy ? '检查中…' : '检查适配器'),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return children;
  }

  List<Widget> _buildIntegrationsSection(ThemeData theme) {
    final cs = theme.colorScheme;
    final children = <Widget>[
      const AppSectionTitle('集成（Miniflux / FreshRSS / Folo）'),
    ];
    if (_integrations.isEmpty) {
      children.add(
        Text(
          '暂未获取到集成配置状态。',
          key: const ValueKey('integrations-empty'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }
    for (final it in _integrations) {
      children.add(
        AppCard(
          key: ValueKey('integration-card-${it.provider}'),
          padding: const EdgeInsets.all(kGapCard),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      integrationProviderLabel(it.provider),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  _tag(
                    it.configured ? '已配置' : '未配置',
                    color: it.configured ? cs.primary : cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  _tag(
                    it.enabled ? '可启用' : '已停用',
                    color: it.enabled ? cs.primary : cs.onSurfaceVariant,
                  ),
                ],
              ),
              if (it.note.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    it.note,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }
    children.add(
      Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text(
          '集成凭据由服务端环境变量配置（MINIFLUX_URL / MINIFLUX_API_TOKEN、FRESHRSS_URL 等），客户端不上传或保存令牌；Folo 暂无公开稳定接口，保持禁用占位。停用集成不影响其他来源与本地核心功能。',
          key: const ValueKey('integrations-note'),
          style: theme.textTheme.labelSmall?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.5,
          ),
        ),
      ),
    );
    return children;
  }

  List<Widget> _buildNewsSection(ThemeData theme) {
    final cs = theme.colorScheme;
    final children = <Widget>[
      const AppSectionTitle('资讯与来源核验（今日简报）'),
      Text(
        '未核实或已过期的资讯不显示「可领取」标签，请以原链接为准；核验字段由服务端简报提供。',
        style: theme.textTheme.labelSmall?.copyWith(
          color: cs.onSurfaceVariant,
          height: 1.45,
        ),
      ),
      const SizedBox(height: 6),
    ];
    if (_briefingLoading) {
      children.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: LinearProgressIndicator(minHeight: 2),
        ),
      );
      return children;
    }
    final error = _briefingError;
    if (error != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            '暂无今日简报核验信息：$error',
            key: const ValueKey('briefing-verification-empty'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      );
      return children;
    }
    final feed = _briefingFeed;
    final items = feed?.items ?? const <BriefingNewsItem>[];
    if (feed == null || !feed.hasBriefing || items.isEmpty) {
      children.add(
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            '今日尚无简报资讯条目。',
            key: const ValueKey('briefing-verification-empty'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      );
      return children;
    }
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final color = item.claimStatus == 'verified'
          ? cs.primary
          : (item.claimStatus == 'expired' ? cs.error : cs.tertiary);
      final meta = <String>[
        if (item.source.isNotEmpty) item.source,
        if ((item.publishedAt ?? '').isNotEmpty) item.publishedAt!,
        if ((item.region ?? '').isNotEmpty) '地区：${item.region}',
        if ((item.expiresAt ?? '').isNotEmpty) '有效期至：${item.expiresAt}',
      ];
      children.add(
        AppCard(
          key: ValueKey('briefing-news-$i'),
          padding: const EdgeInsets.all(kGapCard),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.title.isEmpty ? '（无标题）' : item.title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _tag(
                    key: ValueKey('briefing-news-status-$i'),
                    item.statusLabel,
                    color: color,
                  ),
                  if (item.showClaimable) ...<Widget>[
                    const SizedBox(width: 4),
                    _tag(
                      key: ValueKey('briefing-news-claimable-$i'),
                      '可领取',
                      color: cs.primary,
                    ),
                  ],
                ],
              ),
              if (item.summary.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    item.summary,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
              if (meta.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    meta.join(' · '),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              if ((item.url ?? '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    children: <Widget>[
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
                      IconButton(
                        key: ValueKey('briefing-news-copy-$i'),
                        visualDensity: VisualDensity.compact,
                        tooltip: '复制原链接',
                        icon: const Icon(Icons.copy_rounded, size: 16),
                        onPressed: () async {
                          await Clipboard.setData(
                            ClipboardData(text: item.url!),
                          );
                          if (!mounted) return;
                          _showSnack('已复制原链接');
                        },
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      );
    }
    return children;
  }

  List<Widget> _buildAuthorizedImportSection(ThemeData theme) {
    final cs = theme.colorScheme;
    return <Widget>[
      const AppSectionTitle('授权导入（校园 / 教务 / 车票）'),
      AppCard(
        key: const ValueKey('authorized-import-card'),
        padding: const EdgeInsets.all(kGapCard),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '粘贴你主动提供的车票短信、教务通知、课程表或考试安排文本（或截图识别文本），先预览匹配到的行程/课程/考试/待办，再确认写入；重复项自动跳过。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                key: const ValueKey('authorized-import-open'),
                onPressed: _openAuthorizedImportDialog,
                icon: const Icon(Icons.document_scanner_outlined, size: 18),
                label: const Text('打开授权导入'),
              ),
            ),
          ],
        ),
      ),
    ];
  }
}
