import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../services/api_client.dart';
import '../services/app_state.dart';

/// v1.8 §7 Batch 4：管理员 LLM 路由面板的 HTTP 客户端。
///
/// 端点与字段严格对照 `server/src/routes/llm-admin.ts`：
/// - `GET  /api/admin/llm/overview`           读取 `{ overview }`（或直接 overview 对象）
/// - `PUT  /api/admin/llm/routes`             保存 `{ routes: {feature: profileId|null} }`
/// - `POST /api/admin/llm/probe`              连通性探测 `{ timeout_ms?, profile_id? }` → `{ results[], overview }`
///
/// 所有端点都要求管理员身份（服务端 `assertAdmin`：非管理员 403）。
class LlmAdminApi {
  LlmAdminApi({
    required this.baseUrl,
    required this.apiKey,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
    this.probeTimeout = const Duration(seconds: 45),
  })  : _http = httpClient ?? http.Client(),
        _ownsHttp = httpClient == null;

  final String baseUrl;
  final String apiKey;
  final Duration timeout;
  final Duration probeTimeout;
  final http.Client _http;
  final bool _ownsHttp;

  /// 读取 LLM 路由总览。
  Future<Map<String, dynamic>> fetchOverview() async {
    final res = await _send('GET', '/api/admin/llm/overview');
    return _unwrapOverview(res);
  }

  /// 保存路由映射（只提交有变更的项；`null` 表示恢复自动选择）。
  Future<Map<String, dynamic>> saveRoutes(Map<String, String?> routes) async {
    return _send('PUT', '/api/admin/llm/routes', body: {'routes': routes});
  }

  /// 测试连通性（不传参数时探测全部候选模型）。返回 `{ results, overview? }`。
  Future<Map<String, dynamic>> probe({int? timeoutMs, String? profileId}) async {
    final body = <String, dynamic>{};
    if (timeoutMs != null) body['timeout_ms'] = timeoutMs;
    if (profileId != null && profileId.isNotEmpty) body['profile_id'] = profileId;
    final res = await _send('POST', '/api/admin/llm/probe', body: body, requestTimeout: probeTimeout);
    return res;
  }

  void close() {
    if (_ownsHttp) _http.close();
  }

  Map<String, dynamic> _unwrapOverview(Map<String, dynamic> res) {
    final inner = res['overview'];
    if (inner is Map) return Map<String, dynamic>.from(inner);
    return res;
  }

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration? requestTimeout,
  }) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$base$path');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
      if (apiKey.trim().isNotEmpty) 'X-API-Key': apiKey.trim(),
    };
    final encoded = jsonEncode(body ?? const <String, dynamic>{});
    final limit = requestTimeout ?? timeout;
    final http.Response res;
    switch (method) {
      case 'GET':
        res = await _http.get(uri, headers: headers).timeout(limit);
      case 'PUT':
        res = await _http.put(uri, headers: headers, body: encoded).timeout(limit);
      case 'POST':
        res = await _http.post(uri, headers: headers, body: encoded).timeout(limit);
      default:
        throw ArgumentError.value(method, 'method');
    }
    String raw;
    try {
      raw = utf8.decode(res.bodyBytes);
    } catch (_) {
      raw = res.body;
    }
    Map<String, dynamic> decoded = <String, dynamic>{};
    var parseFailed = false;
    if (raw.trim().isNotEmpty) {
      try {
        final value = jsonDecode(raw);
        if (value is Map) {
          decoded = Map<String, dynamic>.from(value);
        } else {
          decoded = <String, dynamic>{'data': value};
        }
      } catch (_) {
        parseFailed = true;
      }
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final payload = decoded.isEmpty
          ? <String, dynamic>{
              'error': 'http_${res.statusCode}',
              'message': raw.trim().isEmpty ? 'HTTP ${res.statusCode}' : _clip(raw.trim()),
            }
          : decoded;
      throw apiExceptionFromResponse(res.statusCode, payload);
    }
    if (parseFailed) {
      throw ApiException(res.statusCode, '服务端返回了无法解析的响应');
    }
    return decoded;
  }

  String _clip(String text) => text.length > 200 ? '${text.substring(0, 200)}…' : text;
}

/// v1.8 §7 Batch 4 / T17：管理员 LLM 路由管理页。
///
/// 生产接线（见 docs/v18/patch-requests/ai-app.md）：
/// `LlmAdminPage(state: _state)` —— 使用 [AppState.serverUrl] / [AppState.apiKey] /
/// [AppState.isAdmin]。测试可注入 [baseUrl]/[apiKey]/[httpClient]/[isAdmin] 或 [api]。
///
/// 权限：非管理员（`state.isAdmin == false`，或服务端返回 403）只显示无权限提示，
/// 不发起/不展示任何管理数据。
class LlmAdminPage extends StatefulWidget {
  const LlmAdminPage({
    super.key,
    this.state,
    this.baseUrl,
    this.apiKey,
    this.httpClient,
    this.isAdmin,
    this.api,
  }) : assert(state != null || baseUrl != null || api != null, '需要传入 state 或 baseUrl/api');

  final AppState? state;

  /// 测试/独立使用：显式服务地址与 API Key；缺省取 [state]。
  final String? baseUrl;
  final String? apiKey;
  final http.Client? httpClient;

  /// 测试/预览：显式指定管理员身份；缺省取 `state?.isAdmin`（再缺省 true）。
  final bool? isAdmin;

  /// 测试：直接注入 API 客户端。
  final LlmAdminApi? api;

  @override
  State<LlmAdminPage> createState() => _LlmAdminPageState();
}

class _LlmAdminPageState extends State<LlmAdminPage> {
  late final LlmAdminApi _api;
  late final bool _ownsApi;
  late final bool _admin;

  bool _loading = true;
  bool _forbidden = false;
  String? _loadError;
  Map<String, dynamic>? _overview;
  Map<String, String> _routes = <String, String>{};
  Map<String, String> _originalRoutes = <String, String>{};
  bool _saving = false;
  bool _testing = false;
  String _statusText = '正在加载…';
  String _statusKind = 'info';
  List<Map<String, dynamic>> _probeResults = <Map<String, dynamic>>[];
  int? _probeElapsedMs;
  int? _probeAvgLatencyMs;

  @override
  void initState() {
    super.initState();
    _admin = widget.isAdmin ?? widget.state?.isAdmin ?? true;
    final injected = widget.api;
    if (injected != null) {
      _api = injected;
      _ownsApi = false;
    } else {
      _api = LlmAdminApi(
        baseUrl: widget.baseUrl ?? widget.state?.serverUrl ?? '',
        apiKey: widget.apiKey ?? widget.state?.apiKey ?? '',
        httpClient: widget.httpClient,
      );
      _ownsApi = true;
    }
    if (_admin) {
      unawaited(_load());
    } else {
      _forbidden = true;
      _loading = false;
      _statusText = '当前账号不是管理员';
    }
  }

  @override
  void dispose() {
    if (_ownsApi) _api.close();
    super.dispose();
  }

  List<Map<String, dynamic>> get _profiles {
    final raw = _overview?['profiles'];
    if (raw is! List) return const <Map<String, dynamic>>[];
    return raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
  }

  bool get _dirty {
    for (final entry in _routes.entries) {
      if ((_originalRoutes[entry.key] ?? '') != entry.value) return true;
    }
    return false;
  }

  Map<String, String> _parseRoutes(Map<String, dynamic> overview) {
    final out = <String, String>{};
    final rawRoutes = overview['routes'];
    if (rawRoutes is Map) {
      rawRoutes.forEach((key, value) {
        out[key.toString()] = value == null ? '' : value.toString();
      });
    }
    final features = overview['features'];
    if (features is List) {
      for (final feature in features) {
        if (feature is! Map) continue;
        final name = feature['feature']?.toString() ?? '';
        if (name.isEmpty || out.containsKey(name)) continue;
        final profile = feature['profileId'] ?? feature['configuredProfileId'];
        out[name] = profile == null ? '' : profile.toString();
      }
    }
    return out;
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final overview = await _api.fetchOverview();
      if (!mounted) return;
      final routes = _parseRoutes(overview);
      setState(() {
        _overview = overview;
        _routes = routes;
        _originalRoutes = Map<String, String>.from(routes);
        _loading = false;
        _probeResults = <Map<String, dynamic>>[];
        _probeElapsedMs = null;
        _probeAvgLatencyMs = null;
        _statusKind = 'info';
        _statusText = '已加载 ${routes.length} 条用途路由 · ${_profiles.length} 个候选模型';
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.statusCode == 403) {
        setState(() {
          _forbidden = true;
          _loading = false;
          _statusText = '当前账号不是管理员';
        });
        return;
      }
      setState(() {
        _loading = false;
        _loadError = _friendlyError(e);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = _friendlyError(e);
      });
    }
  }

  Future<void> _save() async {
    if (_saving || _testing || _loading) return;
    final changed = <String, String?>{};
    for (final entry in _routes.entries) {
      final original = _originalRoutes[entry.key] ?? '';
      if (original != entry.value) {
        changed[entry.key] = entry.value.isEmpty ? null : entry.value;
      }
    }
    if (changed.isEmpty) {
      setState(() {
        _statusKind = 'info';
        _statusText = '没有需要保存的路由变更';
      });
      return;
    }
    setState(() {
      _saving = true;
      _statusKind = 'info';
      _statusText = '正在保存 ${changed.length} 项路由变更…';
    });
    try {
      final res = await _api.saveRoutes(changed);
      if (!mounted) return;
      final rawOverview = res['overview'];
      final overview = rawOverview is Map
          ? Map<String, dynamic>.from(rawOverview)
          : Map<String, dynamic>.from(_overview ?? const <String, dynamic>{});
      final routes = overview.isEmpty ? Map<String, String>.from(_routes) : _parseRoutes(overview);
      setState(() {
        _saving = false;
        if (overview.isNotEmpty) _overview = overview;
        _routes = routes;
        _originalRoutes = Map<String, String>.from(routes);
        _statusKind = 'ok';
        _statusText = '保存成功：已更新 ${changed.length} 项路由';
      });
      _snack('路由已保存');
    } on ApiException catch (e) {
      if (!mounted) return;
      if (e.statusCode == 403) {
        setState(() {
          _saving = false;
          _forbidden = true;
        });
        return;
      }
      setState(() {
        _saving = false;
        _statusKind = 'error';
        _statusText = '保存失败：${_friendlyError(e)}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _statusKind = 'error';
        _statusText = '保存失败：${_friendlyError(e)}';
      });
    }
  }

  Future<void> _probe() async {
    if (_testing || _saving || _overview == null) return;
    final watch = Stopwatch()..start();
    setState(() {
      _testing = true;
      _statusKind = 'info';
      _statusText = '正在测试连通性…';
    });
    try {
      final res = await _api.probe();
      watch.stop();
      if (!mounted) return;
      final rawResults = res['results'];
      final results = rawResults is List
          ? rawResults.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
          : <Map<String, dynamic>>[];
      final okCount = results.where((r) => r['reachable'] == true).length;
      final failCount = results.length - okCount;
      final latencies = results
          .where((r) => r['reachable'] == true && r['latency_ms'] is num)
          .map((r) => (r['latency_ms'] as num).toDouble())
          .toList();
      int? avg;
      if (latencies.isNotEmpty) {
        avg = (latencies.reduce((a, b) => a + b) / latencies.length).round();
      }
      final elapsed = watch.elapsedMilliseconds;
      String text;
      String kind;
      if (results.isEmpty) {
        text = '连通性测试完成，但服务端未返回任何模型配置 · 耗时 ${elapsed}ms';
        kind = 'info';
      } else if (okCount == 0) {
        final firstError = results
            .map((r) => r['error']?.toString() ?? '')
            .firstWhere((e) => e.isNotEmpty, orElse: () => '');
        text = '连接失败：全部 $failCount 个模型不可达'
            '${firstError.isEmpty ? '' : '（$firstError）'} · 耗时 ${elapsed}ms';
        kind = 'error';
      } else {
        text = '连接正常：$okCount 个可达'
            '${failCount > 0 ? '，$failCount 个失败' : ''}'
            '${avg != null ? ' · 平均延迟 ${avg}ms' : ''} · 耗时 ${elapsed}ms';
        kind = 'ok';
      }
      final rawOverview = res['overview'];
      setState(() {
        _testing = false;
        _probeResults = results;
        _probeElapsedMs = elapsed;
        _probeAvgLatencyMs = avg;
        _statusKind = kind;
        _statusText = text;
        if (rawOverview is Map) {
          // 探测后服务端会刷新各 profile 的 probe 结果；只更新档案展示，
          // 不覆盖尚未保存的路由草稿。
          _overview = Map<String, dynamic>.from(rawOverview);
        }
      });
    } catch (e) {
      watch.stop();
      if (!mounted) return;
      setState(() {
        _testing = false;
        _probeResults = <Map<String, dynamic>>[];
        _probeElapsedMs = null;
        _statusKind = 'error';
        _statusText = '连接测试失败：${_friendlyError(e)}';
      });
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  String _friendlyError(Object e) {
    if (e is ApiException) {
      if (e.statusCode == 403) return '无权限（403）';
      if (e.statusCode == 401) return '未登录或 API Key 无效（401）';
      final message = e.message.trim();
      return message.isEmpty ? 'HTTP ${e.statusCode}' : '$message（HTTP ${e.statusCode}）';
    }
    if (e is TimeoutException) return '请求超时，请检查服务器网络后重试';
    final text = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '').trim();
    return text.isEmpty ? '网络或服务异常' : text;
  }

  String _profileLabel(Map<String, dynamic> profile) {
    final id = (profile['id'] ?? '').toString();
    final model = (profile['model'] ?? '').toString();
    if (model.isEmpty || model == id) return id;
    return '$id · $model';
  }

  String _featureLabel(String feature) {
    switch (feature) {
      case 'chat':
        return '对话 chat';
      case 'plan':
        return '规划 plan';
      case 'vision':
        return '视觉理解 vision';
      case 'recognize':
        return '图片识别 recognize';
      case 'report':
        return '报告 report';
      case 'summary':
        return '摘要 summary';
      case 'briefing':
        return '简报 briefing';
      case 'weekly':
        return '周报 weekly';
      case 'monthly':
        return '月报 monthly';
      case 'form-image':
        return '表单图片 form-image';
      case 'payment-image':
        return '支付图片 payment-image';
      case 'course-image':
        return '课程图片 course-image';
      case 'kitchen-match':
        return '冰箱匹配 kitchen-match';
      case 'test':
        return '测试 test';
      default:
        return feature;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('LLM 路由管理'),
        actions: [
          if (!_forbidden)
            IconButton(
              key: const ValueKey('llm_admin_refresh'),
              tooltip: '刷新',
              onPressed: (_loading || _saving || _testing) ? null : _load,
              icon: const Icon(Icons.refresh_rounded),
            ),
        ],
      ),
      body: _buildBody(cs),
      bottomNavigationBar: _buildBottomBar(cs),
    );
  }

  Widget _buildBody(ColorScheme cs) {
    if (_forbidden) return _buildForbidden(cs);
    if (_loading && _overview == null) {
      return const Center(
        child: CircularProgressIndicator(key: ValueKey('llm_admin_loading')),
      );
    }
    if (_loadError != null && _overview == null) {
      return _buildLoadError(cs, _loadError!);
    }
    if (_overview == null) return _buildLoadError(cs, '暂无数据');
    return _buildContent(cs, _overview!);
  }

  Widget _buildForbidden(ColorScheme cs) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline_rounded, size: 46, color: cs.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              '仅管理员可访问',
              key: const ValueKey('llm_admin_forbidden'),
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              '当前账号没有管理 LLM 路由的权限，请联系家庭管理员。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadError(ColorScheme cs, String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 44, color: cs.error),
            const SizedBox(height: 12),
            Text('加载失败', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text(
              message,
              key: const ValueKey('llm_admin_error'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('llm_admin_retry'),
              onPressed: _loading ? null : _load,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget? _buildBottomBar(ColorScheme cs) {
    if (_forbidden) return null;
    if (_loadError != null && _overview == null) return null;
    final busy = _saving || _testing || _loading;
    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface,
          border: Border(top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4))),
        ),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
        child: Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                key: const ValueKey('llm_admin_save'),
                onPressed: (busy || !_dirty || _overview == null) ? null : _save,
                icon: _saving
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.save_rounded, size: 18),
                label: Text(_saving ? '保存中…' : (_dirty ? '保存路由（有未保存修改）' : '保存路由')),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton.icon(
              key: const ValueKey('llm_admin_test'),
              onPressed: (busy || _overview == null) ? null : _probe,
              icon: _testing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.network_check_rounded, size: 18),
              label: Text(_testing ? '测试中…' : '测试连接'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContent(ColorScheme cs, Map<String, dynamic> overview) {
    final children = <Widget>[];
    children.add(_buildStatusBanner(cs));
    children.add(const SizedBox(height: 8));

    children.add(_sectionTitle(cs, '用途路由', '为每个用途选择候选模型，保存后由服务端热生效（仅提交有改动的项）'));
    if (_routes.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          '服务端未返回任何用途路由配置',
          key: const ValueKey('llm_admin_empty_routes'),
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
      ));
    } else {
      for (final feature in _routes.keys) {
        children.add(_buildRouteField(cs, feature));
      }
    }
    children.add(const SizedBox(height: 8));

    final profiles = _profiles;
    children.add(_sectionTitle(cs, '候选模型', '共 ${profiles.length} 个档案（来自服务端 registry / 环境变量，只读）'));
    if (profiles.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          '暂无候选模型，请先在服务端配置 LLM_PROFILES 或环境变量',
          key: const ValueKey('llm_admin_empty_profiles'),
          style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
        ),
      ));
    } else {
      for (final profile in profiles) {
        children.add(_buildProfileTile(cs, profile));
      }
    }

    final budget = _buildBudgetSection(cs, overview);
    if (budget != null) children.add(budget);

    if (_probeResults.isNotEmpty) {
      children.add(_sectionTitle(
        cs,
        '最近一次连通性测试',
        '${_probeResults.where((r) => r['reachable'] == true).length}/${_probeResults.length} 可达'
            '${_probeAvgLatencyMs != null ? ' · 平均延迟 ${_probeAvgLatencyMs}ms' : ''}'
            '${_probeElapsedMs != null ? ' · 客户端耗时 ${_probeElapsedMs}ms' : ''}',
      ));
      for (final result in _probeResults) {
        children.add(_buildProbeRow(cs, result));
      }
    }

    final extras = _buildExtras(cs, overview);
    if (extras != null) children.add(extras);

    children.add(const SizedBox(height: 12));
    return ListView(
      key: const ValueKey('llm_admin_list'),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
      children: children,
    );
  }

  Widget _buildStatusBanner(ColorScheme cs) {
    Color color;
    IconData icon;
    switch (_statusKind) {
      case 'ok':
        color = Colors.green.shade700;
        icon = Icons.check_circle_outline_rounded;
      case 'error':
        color = cs.error;
        icon = Icons.error_outline_rounded;
      default:
        color = cs.onSurfaceVariant;
        icon = Icons.info_outline_rounded;
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _statusText,
              key: const ValueKey('llm_admin_status'),
              style: TextStyle(fontSize: 12.5, color: color, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(ColorScheme cs, String title, [String? subtitle]) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.bold)),
          if (subtitle != null && subtitle.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(subtitle, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ),
        ],
      ),
    );
  }

  List<DropdownMenuItem<String>> _routeItems(String selected) {
    final items = <DropdownMenuItem<String>>[
      const DropdownMenuItem<String>(
        value: '',
        child: Text('自动（未指定，按回退链选择）', overflow: TextOverflow.ellipsis),
      ),
    ];
    final seen = <String>{''};
    for (final profile in _profiles) {
      final id = (profile['id'] ?? '').toString();
      if (id.isEmpty || !seen.add(id)) continue;
      final enabled = profile['enabled'] != false;
      final configured = profile['configured'] != false;
      final suffix = !enabled ? '（已禁用）' : (!configured ? '（未配置 Key）' : '');
      items.add(DropdownMenuItem<String>(
        value: id,
        child: Text('${_profileLabel(profile)}$suffix', overflow: TextOverflow.ellipsis),
      ));
    }
    if (!seen.contains(selected)) {
      items.add(DropdownMenuItem<String>(
        value: selected,
        child: Text('$selected（当前配置，不在候选列表）', overflow: TextOverflow.ellipsis),
      ));
    }
    return items;
  }

  Widget _buildRouteField(ColorScheme cs, String feature) {
    final selected = _routes[feature] ?? '';
    final original = _originalRoutes[feature] ?? '';
    final changed = selected != original;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: _featureLabel(feature),
          helperText: changed ? '已修改：$original → ${selected.isEmpty ? '自动' : selected}（保存后生效）' : '用途 $feature',
          helperStyle: TextStyle(fontSize: 11.5, color: changed ? cs.primary : cs.onSurfaceVariant),
          isDense: true,
          contentPadding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          border: const OutlineInputBorder(),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<String>(
            key: ValueKey('llm_admin_route_$feature'),
            value: selected,
            isExpanded: true,
            isDense: true,
            items: _routeItems(selected),
            onChanged: (_saving || _testing || _loading)
                ? null
                : (value) {
                    setState(() => _routes[feature] = value ?? '');
                  },
          ),
        ),
      ),
    );
  }

  Widget _buildProfileTile(ColorScheme cs, Map<String, dynamic> profile) {
    final id = (profile['id'] ?? '').toString();
    final model = (profile['model'] ?? '').toString();
    final enabled = profile['enabled'] != false;
    final configured = profile['configured'] != false;
    final fromLegacy = profile['from_legacy'] == true;
    final baseUrl = (profile['base_url'] ?? '').toString();
    final keyMasked = (profile['key_masked'] ?? '').toString();
    final caps = profile['capabilities'];
    final chips = <Widget>[];
    if (caps is Map) {
      if (caps['tools'] == true) chips.add(_chip(cs, '工具'));
      if (caps['vision'] == true) chips.add(_chip(cs, '视觉'));
      if (caps['jsonMode'] == true) chips.add(_chip(cs, 'JSON'));
      if (caps['stream'] == true) chips.add(_chip(cs, '流式'));
      final maxContext = caps['maxContext'];
      if (maxContext is num && maxContext > 0) chips.add(_chip(cs, '上下文 ${maxContext.round()}'));
    }
    final probe = profile['probe'];
    String? probeText;
    if (probe is Map) {
      final reachable = probe['reachable'] == true;
      final latency = probe['latencyMs'] ?? probe['latency_ms'];
      final error = probe['error']?.toString() ?? '';
      if (reachable) {
        probeText = '最近探测：可达${latency is num ? ' · ${latency.round()}ms' : ''}';
      } else {
        probeText = '最近探测：失败${error.isEmpty ? '' : ' · $error'}';
      }
    }
    return Container(
      key: ValueKey('llm_admin_profile_$id'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  model.isEmpty ? id : '$id · $model',
                  style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (fromLegacy) _badge(cs, '旧环境变量', cs.onSurfaceVariant),
              const SizedBox(width: 4),
              _badge(
                cs,
                !enabled ? '已禁用' : (configured ? '可用' : '未配置 Key'),
                !enabled || !configured ? Colors.orange.shade700 : Colors.green.shade700,
              ),
            ],
          ),
          if (baseUrl.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(baseUrl, style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant), overflow: TextOverflow.ellipsis),
            ),
          if (keyMasked.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Text('Key：$keyMasked', style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
            ),
          if (chips.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(spacing: 5, runSpacing: 5, children: chips),
            ),
          if (probeText != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                probeText,
                style: TextStyle(
                  fontSize: 11.5,
                  color: probe is Map && probe['reachable'] == true ? Colors.green.shade700 : cs.error,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _chip(ColorScheme cs, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: cs.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: TextStyle(fontSize: 11, color: cs.primary, fontWeight: FontWeight.w600)),
    );
  }

  Widget _badge(ColorScheme cs, String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600)),
    );
  }

  Widget _buildProbeRow(ColorScheme cs, Map<String, dynamic> result) {
    final id = (result['profile_id'] ?? result['profileId'] ?? '-').toString();
    final reachable = result['reachable'] == true;
    final latency = result['latency_ms'] ?? result['latencyMs'];
    final error = result['error']?.toString() ?? '';
    final model = result['model']?.toString() ?? '';
    final text = reachable
        ? '$id${model.isEmpty ? '' : '（$model）'} · 可达${latency is num ? ' · ${latency.round()}ms' : ' · 延迟未知'}'
        : '$id · 失败${error.isEmpty ? '' : '：$error'}';
    final color = reachable ? Colors.green.shade700 : cs.error;
    return Container(
      key: ValueKey('llm_admin_probe_$id'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(reachable ? Icons.wifi_tethering_rounded : Icons.wifi_tethering_error_rounded, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, color: color))),
        ],
      ),
    );
  }

  Widget? _buildBudgetSection(ColorScheme cs, Map<String, dynamic> overview) {
    final out = <Widget>[];
    final rawBudget = overview['quota'] ?? overview['budget'] ?? overview['limits'];
    if (rawBudget is Map && rawBudget.isNotEmpty) {
      out.add(_sectionTitle(cs, '预算 / 配额', '服务端 LLM 总览返回的额度信息'));
      for (final entry in rawBudget.entries) {
        out.add(Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text('${entry.key}：${_displayValue(entry.value)}', style: const TextStyle(fontSize: 12.5)),
        ));
      }
    } else if (rawBudget != null) {
      out.add(_sectionTitle(cs, '预算 / 配额'));
      out.add(Text('$rawBudget', style: const TextStyle(fontSize: 12.5)));
    }
    final audit = overview['audit'];
    if (audit is Map && audit.isNotEmpty) {
      final parts = <String>[];
      if (audit['buffer_size'] != null) parts.add('审计缓冲 ${audit['buffer_size']} 条');
      if (audit['table'] != null) parts.add('审计表 ${audit['table']}');
      if (parts.isNotEmpty) {
        out.add(_sectionTitle(cs, '用量与审计'));
        out.add(Text(parts.join(' · '), style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)));
      }
    }
    if (out.isEmpty) return null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: out),
    );
  }

  String _displayValue(Object? value) {
    if (value == null) return '-';
    if (value is Map) {
      return value.entries.map((e) => '${e.key}=${e.value}').join('，');
    }
    if (value is List) return value.join('，');
    return value.toString();
  }

  Widget? _buildExtras(ColorScheme cs, Map<String, dynamic> overview) {
    final lines = <String>[];
    final version = overview['version']?.toString() ?? '';
    final updatedAt = overview['updated_at']?.toString() ?? '';
    if (version.isNotEmpty || updatedAt.isNotEmpty) {
      lines.add('配置版本 ${version.isEmpty ? '-' : version}${updatedAt.isEmpty ? '' : ' · 更新于 $updatedAt'}');
    }
    final persistence = overview['persistence'];
    if (persistence is Map) {
      final enabled = persistence['enabled'] == true;
      final loaded = persistence['loaded_from_store'] == true;
      final saveOk = persistence['last_save_ok'];
      final store = persistence['store_table']?.toString() ?? '';
      lines.add('持久化：${enabled ? '已启用' : '未启用'}${enabled ? '（${loaded ? '已从存储加载' : '使用默认/环境配置'}${store.isEmpty ? '' : '，存储表 $store'}${saveOk == false ? '，最近保存失败' : ''}）' : ''}');
    }
    final fallbackOrder = overview['fallback_order'];
    if (fallbackOrder is List && fallbackOrder.isNotEmpty) {
      lines.add('回退顺序：${fallbackOrder.join(' → ')}');
    }
    final disabled = overview['disabled_profiles'];
    if (disabled is List && disabled.isNotEmpty) {
      lines.add('已禁用档案：${disabled.join('、')}');
    }
    final gray = overview['gray'];
    if (gray is Map && gray.isNotEmpty) {
      final parts = <String>[];
      gray.forEach((feature, config) {
        if (config is Map) {
          parts.add('$feature → ${config['profile'] ?? '-'} ${config['percent'] ?? '-'}%');
        }
      });
      if (parts.isNotEmpty) lines.add('灰度：${parts.join('；')}');
    }
    final shadow = overview['shadow'];
    if (shadow is Map && shadow.isNotEmpty) {
      final parts = <String>[];
      shadow.forEach((feature, profile) {
        if (profile != null && profile.toString().isNotEmpty) parts.add('$feature → $profile');
      });
      if (parts.isNotEmpty) lines.add('影子：${parts.join('；')}');
    }
    if (lines.isEmpty) return null;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Container(
        key: const ValueKey('llm_admin_extras'),
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('运行信息（只读）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
            const SizedBox(height: 4),
            for (final line in lines)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(line, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
          ],
        ),
      ),
    );
  }
}
