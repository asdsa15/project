import 'package:flutter/material.dart';

import '../services/api_client.dart';

/// 1.4.7：AI 助手设置页（成员个人大模型凭据 BYOK）。
///
/// 页面只消费服务端返回的 [LlmSettingsView] 视图，永远不持有/回显已保存的明文 Key：
/// 保存过的 Key 只通过 `key_masked` 显示掩码。API Key 输入框每次保存成功后清空。
class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({super.key, required this.client});

  final LifeOsApiClient client;

  @override
  State<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends State<AiSettingsPage> {
  final _apiKeyCtrl = TextEditingController();
  final _baseUrlCtrl = TextEditingController();
  final _modelCtrl = TextEditingController();

  Map<String, dynamic>? _view;
  Map<String, dynamic>? _testResult;
  bool _loading = true;
  bool _busy = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _apiKeyCtrl.dispose();
    _baseUrlCtrl.dispose();
    _modelCtrl.dispose();
    super.dispose();
  }

  static String _text(Map<String, dynamic>? map, String key) {
    final v = map?[key];
    return v == null ? '' : v.toString();
  }

  static String _errText(Object e) {
    if (e is ApiException) {
      return e.message.trim().isEmpty ? 'HTTP ${e.statusCode}' : e.message;
    }
    final s = e.toString();
    return s.startsWith('Exception: ') ? s.substring(11) : s;
  }

  Map<String, dynamic> get _defaults {
    final raw = _view?['defaults'];
    if (raw is Map) {
      return raw.map((k, v) => MapEntry(k.toString(), v));
    }
    return const <String, dynamic>{};
  }

  bool get _hasOwnKey => _view?['has_own_key'] == true;

  bool get _viewConfigured =>
      _view?['configured'] == true || _view?['source'] == 'member';

  String get _sourceLabel {
    final source = _text(_view, 'source');
    if (_hasOwnKey || source == 'member') return '个人 Key';
    if (_view?['server_configured'] == true || source == 'server') {
      return '服务端共享 Key';
    }
    return '未配置';
  }

  String get _keyHint {
    final masked = _text(_view, 'key_masked');
    if (_hasOwnKey && masked.isNotEmpty) {
      return '已保存 $masked · 留空则保持不变';
    }
    return '留空则保持不变';
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 把服务端视图写回表单（Base URL / 模型取生效值，空则回退默认值）。
  void _applyView(Map<String, dynamic> view, {bool resetTest = false}) {
    final defaultsRaw = view['defaults'];
    final defaults = defaultsRaw is Map
        ? defaultsRaw.map((k, v) => MapEntry(k.toString(), v))
        : const <String, dynamic>{};
    final serverBase = _text(view, 'base_url');
    final serverModel = _text(view, 'model');
    _view = view;
    _apiKeyCtrl.clear();
    _baseUrlCtrl.text = serverBase.isNotEmpty
        ? serverBase
        : _text(defaults, 'base_url');
    _modelCtrl.text = serverModel.isNotEmpty
        ? serverModel
        : _text(defaults, 'model');
    if (resetTest) _testResult = null;
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final view = await widget.client.getAiSettings();
      if (!mounted) return;
      setState(() {
        _applyView(view, resetTest: true);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = _errText(e);
        _loading = false;
      });
    }
  }

  /// 保存当前表单。仅当 Key 输入框非空时下发 `apiKey`，空表示保持已保存的 Key。
  /// 成功返回服务端视图；失败已提示并返回 null。
  Future<Map<String, dynamic>?> _save({bool showSnack = true}) async {
    if (_busy) return null;
    final apiKey = _apiKeyCtrl.text.trim();
    setState(() => _busy = true);
    try {
      final view = await widget.client.saveAiSettings(
        apiKey: apiKey.isEmpty ? null : apiKey,
        baseUrl: _baseUrlCtrl.text.trim(),
        model: _modelCtrl.text.trim(),
      );
      if (!mounted) return view;
      setState(() => _applyView(view));
      if (showSnack) _snack('已保存');
      return view;
    } catch (e) {
      _snack('保存失败：${_errText(e)}');
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 测试连接：先把当前表单（含非空 Key）保存，再用生效配置做一次最小对话测试。
  Future<void> _test() async {
    if (_busy) return;
    final saved = await _save(showSnack: false);
    if (saved == null || !mounted) return;
    setState(() {
      _busy = true;
      _testResult = null;
    });
    try {
      final res = await widget.client.testAiSettings();
      if (!mounted) return;
      setState(() => _testResult = res);
      final ok = res['ok'] == true;
      if (ok) {
        final ms = res['latency_ms'];
        _snack('连接成功${ms == null ? '' : '（${ms}ms）'}');
      } else {
        final err = _text(res, 'error');
        _snack('连接失败${err.isEmpty ? '' : '：$err'}');
      }
    } catch (e) {
      final msg = _errText(e);
      if (!mounted) return;
      setState(() => _testResult = {'ok': false, 'error': msg});
      _snack('测试失败：$msg');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 清除个人配置（二次确认），之后回退服务端共享 Key。
  Future<void> _clear() async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除个人配置'),
        content: const Text('将删除你保存在家庭服务器的个人 API Key 与地址/模型设置，之后回退使用服务端默认 Key。确定继续？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('ai-settings-clear-confirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final view = await widget.client.clearAiSettings();
      if (!mounted) return;
      setState(() => _applyView(view, resetTest: true));
      _snack('已清除个人配置');
    } catch (e) {
      _snack('清除失败：${_errText(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _restoreDefaultAddress() {
    final def = _text(_defaults, 'base_url');
    if (def.isEmpty) {
      _snack('服务端未提供默认地址，可留空以使用默认值');
      return;
    }
    setState(() => _baseUrlCtrl.text = def);
    _snack('已填入默认地址，点击「保存」生效');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('AI 助手设置')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _loadError != null
          ? _buildLoadError(cs)
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.all(14),
                children: [
                  if (_busy)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 10),
                      child: LinearProgressIndicator(),
                    ),
                  _buildStatusCard(cs),
                  const SizedBox(height: 12),
                  _buildFormCard(cs),
                  if (_testResult != null) ...[
                    const SizedBox(height: 12),
                    _buildTestResultCard(cs),
                  ],
                  const SizedBox(height: 12),
                  _buildAboutCard(cs),
                ],
              ),
            ),
    );
  }

  Widget _buildLoadError(ColorScheme cs) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_outlined, size: 44, color: cs.error),
            const SizedBox(height: 10),
            Text(
              '加载 AI 设置失败：$_loadError',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              key: const ValueKey('ai-settings-retry'),
              onPressed: _load,
              icon: const Icon(Icons.refresh),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value, {Key? valueKey}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: SelectableText(
              value.isEmpty ? '—' : value,
              key: valueKey,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard(ColorScheme cs) {
    final masked = _text(_view, 'key_masked');
    final configured = _viewConfigured;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.smart_toy_outlined, color: cs.primary),
                const SizedBox(width: 6),
                Text(
                  '当前生效配置',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ],
            ),
            const Divider(height: 20),
            _infoRow(
              '配置来源',
              _sourceLabel,
              valueKey: const ValueKey('ai-settings-source'),
            ),
            _infoRow(
              '生效模型',
              _text(_view, 'model'),
              valueKey: const ValueKey('ai-settings-effective-model'),
            ),
            _infoRow(
              '生效 Base URL',
              _text(_view, 'base_url'),
              valueKey: const ValueKey('ai-settings-effective-base-url'),
            ),
            _infoRow(
              '已保存 Key',
              masked.isEmpty ? '—' : masked,
              valueKey: const ValueKey('ai-settings-key-masked'),
            ),
            if (!configured) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.errorContainer.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      size: 18,
                      color: cs.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '尚未配置大模型：请填写下面的个人 API Key，或联系管理员配置服务端默认 Key。',
                        style: TextStyle(fontSize: 12, color: cs.onErrorContainer),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  InputDecoration _fieldDecoration({
    required String label,
    required IconData icon,
    String? hint,
    String? helper,
  }) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      helperText: helper,
      helperMaxLines: 2,
      hintMaxLines: 2,
      prefixIcon: Icon(icon, size: 20),
      border: const OutlineInputBorder(),
      isDense: true,
    );
  }

  Widget _buildFormCard(ColorScheme cs) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('个人配置', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '只影响你自己。留空的项目自动回退服务端默认值。',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('ai-settings-api-key'),
              controller: _apiKeyCtrl,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: _fieldDecoration(
                label: 'API Key',
                icon: Icons.key_outlined,
                hint: _keyHint,
                helper: '保存后只显示掩码；输入框不会回显已保存的 Key',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('ai-settings-base-url'),
              controller: _baseUrlCtrl,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: _fieldDecoration(
                label: 'Base URL',
                icon: Icons.link_outlined,
                hint: 'OpenAI 兼容接口地址，如 https://token.sensenova.cn/v1',
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: _busy ? null : _restoreDefaultAddress,
                child: const Text('恢复默认地址'),
              ),
            ),
            const SizedBox(height: 4),
            TextField(
              key: const ValueKey('ai-settings-model'),
              controller: _modelCtrl,
              autocorrect: false,
              decoration: _fieldDecoration(
                label: '模型名',
                icon: Icons.memory_outlined,
                hint: '如 sensenova-6.9-flash',
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  key: const ValueKey('ai-settings-save'),
                  onPressed: _busy ? null : () => _save(),
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: const Text('保存'),
                ),
                OutlinedButton.icon(
                  key: const ValueKey('ai-settings-test'),
                  onPressed: _busy ? null : _test,
                  icon: const Icon(Icons.wifi_tethering, size: 18),
                  label: const Text('测试连接'),
                ),
                if (_hasOwnKey)
                  OutlinedButton.icon(
                    key: const ValueKey('ai-settings-clear'),
                    onPressed: _busy ? null : _clear,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: cs.error,
                      side: BorderSide(color: cs.error.withValues(alpha: 0.5)),
                    ),
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('清除个人配置'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTestResultCard(ColorScheme cs) {
    final res = _testResult ?? const <String, dynamic>{};
    final ok = res['ok'] == true;
    final latency = _text(res, 'latency_ms');
    final reply = _text(res, 'reply');
    final error = _text(res, 'error');
    final fg = ok ? cs.primary : cs.error;
    return Card(
      key: const ValueKey('ai-settings-test-result'),
      color: ok ? cs.primaryContainer.withValues(alpha: 0.35) : cs.errorContainer.withValues(alpha: 0.5),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  ok ? Icons.check_circle_outline : Icons.error_outline,
                  color: fg,
                  size: 20,
                ),
                const SizedBox(width: 6),
                Text(
                  ok ? '连接成功' : '连接失败',
                  style: TextStyle(fontWeight: FontWeight.w600, color: fg),
                ),
                if (latency.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Text(
                    '耗时 ${latency}ms',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
            if (ok && reply.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('模型回复：$reply', style: const TextStyle(fontSize: 13)),
            ],
            if (!ok && error.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '原因：$error',
                style: TextStyle(fontSize: 13, color: cs.onErrorContainer),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAboutCard(ColorScheme cs) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.info_outline, size: 18, color: cs.onSurfaceVariant),
                const SizedBox(width: 6),
                Text(
                  '关于 AI 助手密钥',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '每个成员可填自己的大模型 API Key（OpenAI 兼容接口），不填则使用服务端默认 Key。',
              style: TextStyle(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 4),
            const Text(
              'Key 仅保存在家庭服务器、加密存储、只显示尾号；清除后立即失效。',
              style: TextStyle(fontSize: 12.5, height: 1.5),
            ),
            const SizedBox(height: 4),
            const Text(
              '示例：SenseNova https://token.sensenova.cn/v1 / sensenova-6.9-flash',
              style: TextStyle(fontSize: 12.5, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}
