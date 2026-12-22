// §13.2 / §13.5 意见反馈与报障页（离线优先；默认不直接上传）。
//
// - 分类：故障/无响应/慢/结果不对/重复/丢失/异常退出/想法/好用/希望更方便/建议；
// - 自动填充白名单元数据（时间/构建/页面/动作/网络提示/最近操作与请求号/最近异常摘要）；
// - 支持离线预览、复制到剪贴板、导出 JSON 文件（含故障单模板 + 五分钟分诊清单）；
// - v1.6：可选「同时发送给家庭意见箱」（默认关闭，需用户显式打开并点击发送；
//   POST /api/feedback 只发送 category/text/page/action/app_version 白名单字段，不含 API Key）；
//   离线/失败时保留本机副本且不自动重试。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/admin_ops_service.dart';
import '../../services/app_state.dart';
import '../../services/error_log_store.dart';
import '../../services/feedback_service.dart';
import '../../utils/app_version.dart';
import 'settings_ui.dart';

class FeedbackPage extends StatefulWidget {
  final AppState state;

  /// 预选分类（默认「故障」）。
  final String? initialCategory;

  /// 页面/功能标签（自动填充用）。
  final String? pageLabel;

  /// 动作标签（自动填充用）。
  final String? actionLabel;

  /// 预填描述（如从异常记录/同步失败项带入，自动脱敏后展示）。
  final String? prefillText;

  /// 是否附带最近异常摘要（仅类型/计数/页面，不含原始消息）。
  final bool includeErrorContext;

  /// 测试可注入：导出目录（默认 `应用文档目录/LifeOSFeedback`）。
  final String? exportDirectory;

  /// 测试可注入的固定时间。
  final DateTime? now;

  /// 测试可注入：家庭意见箱服务（缺省读取 SharedPreferences 的地址与密钥）。
  final AdminOpsService? ops;

  const FeedbackPage({
    super.key,
    required this.state,
    this.initialCategory,
    this.pageLabel,
    this.actionLabel,
    this.prefillText,
    this.includeErrorContext = false,
    this.exportDirectory,
    this.now,
    this.ops,
  });

  @override
  State<FeedbackPage> createState() => _FeedbackPageState();
}

class _FeedbackPageState extends State<FeedbackPage> {
  AppState get s => widget.state;

  late String _category;
  late final TextEditingController _textCtrl;
  late final AdminOpsService _ops;
  late final bool _ownsOps;
  String? _lastExportPath;

  // 家庭意见箱（可选、显式、默认关闭；发送失败/离线不自动重试）。
  bool _alsoInbox = false;
  bool _inboxSending = false;
  String _inboxState = ''; // '' | sent | queued | failed
  String _inboxMessage = '';

  static const String _pageLabel = '意见反馈';

  @override
  void initState() {
    super.initState();
    final init = (widget.initialCategory ?? '').trim();
    _category = FeedbackCategories.all.contains(init)
        ? init
        : FeedbackCategories.fault;
    _textCtrl = TextEditingController(
      text: redactSensitiveText((widget.prefillText ?? '').trim()),
    );
    _ops = widget.ops ?? AdminOpsService();
    _ownsOps = widget.ops == null;
    ErrorLogStore.instance.currentPageLabel = _pageLabel;
  }

  @override
  void dispose() {
    if (ErrorLogStore.instance.currentPageLabel == _pageLabel) {
      ErrorLogStore.instance.currentPageLabel = '';
    }
    if (_ownsOps) _ops.close();
    _textCtrl.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  FeedbackEnvelope _buildEnvelope() {
    final connectionState = !s.isConfigured
        ? 'offline'
        : (s.lastSyncedAt == null ? 'configured_unsynced' : 'configured');
    return FeedbackService.buildEnvelope(
      category: _category,
      text: _textCtrl.text,
      page: widget.pageLabel ?? _pageLabel,
      action: widget.actionLabel ?? '',
      includeErrorContext: widget.includeErrorContext,
      connectionState: connectionState,
      lastSyncAt: s.lastSyncTime ?? '',
      failedResources: s.failedResources,
      pendingOutbox: s.pendingOutboxCount,
      failedOutbox: s.failedOutboxCount,
      chatPending: s.chatPendingCount,
      now: widget.now,
    );
  }

  Future<void> _copy(FeedbackEnvelope env) async {
    try {
      await Clipboard.setData(ClipboardData(text: env.toPrettyJson()));
      _toast('已复制反馈内容（离线，未上传）');
    } catch (_) {
      _toast('复制失败：无法访问剪贴板');
    }
  }

  Future<void> _export(FeedbackEnvelope env) async {
    try {
      final file = await FeedbackService.exportFeedbackFile(
        env,
        directory: widget.exportDirectory,
        now: widget.now,
      );
      if (!mounted) return;
      setState(() => _lastExportPath = file.path);
      _toast('已导出反馈文件：${file.path}');
    } catch (_) {
      _toast('导出失败：无法写入文件');
    }
  }

  /// 显式发送到家庭意见箱（默认关闭）：只发白名单字段；离线/失败不自动重试，保留本机副本。
  Future<void> _sendToInbox(FeedbackEnvelope env) async {
    if (_inboxSending) return;
    final text = _textCtrl.text.trim();
    if (text.isEmpty) {
      setState(() {
        _inboxState = 'failed';
        _inboxMessage = '请先填写问题描述，再发送到家庭意见箱';
      });
      return;
    }
    setState(() {
      _inboxSending = true;
      _inboxState = '';
      _inboxMessage = '';
    });
    final meta = env.metadata;
    final page = (meta['page'] ?? '').toString();
    final action = (meta['action'] ?? '').toString();
    try {
      if (!s.isConfigured) {
        throw AdminOpsApiException(0, '尚未连接服务器');
      }
      final item = await _ops.submitFamilyFeedback(
        category: FeedbackCategories.groupOf(env.category),
        text: redactSensitiveText(text, maxLength: 2000),
        page: page,
        action: action,
        appVersion: kAppVersion,
      );
      if (!mounted) return;
      setState(() {
        _inboxSending = false;
        _inboxState = 'sent';
        _inboxMessage = '已发送给家庭意见箱（状态：${item.statusLabel}）';
      });
      _toast('已发送给家庭意见箱');
    } catch (e) {
      if (!mounted) return;
      final msg = e is AdminOpsApiException ? e.message : e.toString();
      final offline = !s.isConfigured || (e is AdminOpsApiException && e.statusCode == 0);
      setState(() {
        _inboxSending = false;
        _inboxState = offline ? 'queued' : 'failed';
        _inboxMessage = offline
            ? '未发送（离线）：已保留本机反馈，可复制或导出；不会自动重试。'
            : '未发送：$msg（已保留本机副本，不会自动重试）';
      });
      _toast(offline ? '未发送到家庭意见箱（离线，已保留本机副本）' : '未发送到家庭意见箱：$msg');
    }
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 78,
            child: Text(
              label,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(fontSize: 12.5, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewBox(BuildContext context, String keyName, String text) {
    final cs = Theme.of(context).colorScheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 200),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
        ),
        child: SingleChildScrollView(
          key: ValueKey(keyName),
          child: SelectableText(
            text,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              height: 1.4,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final env = _buildEnvelope();
        final meta = env.metadata;
        final recentOps = (meta['recent_operations'] as List?)?.length ?? 0;
        final recentReq = (meta['recent_request_ids'] as List?)?.length ?? 0;
        final errorCount = (meta['recent_errors'] as List?)?.length ?? 0;
        return SettingsScaffold(
          title: '意见反馈与报障',
          children: [
            const SettingsSectionLabel('反馈类型'),
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final cat in FeedbackCategories.all)
                      ChoiceChip(
                        key: ValueKey('feedback_v23_category_$cat'),
                        label: Text(cat),
                        selected: _category == cat,
                        onSelected: (_) => setState(() => _category = cat),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '意见箱分组：${env.group}（故障类含无响应/慢/结果不对/重复/丢失/异常退出）',
                  key: const ValueKey('feedback_v23_group_label'),
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
            const SettingsSectionLabel('问题描述（仅本人填写）'),
            SettingsCard(
              padding: const EdgeInsets.all(12),
              children: [
                TextField(
                  key: const ValueKey('feedback_v23_text_field'),
                  controller: _textCtrl,
                  minLines: 3,
                  maxLines: 6,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    hintText: '例如：点开某页面后一直转圈；或希望某个操作更方便…',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                const SettingsNote(
                  '正文仅保存在本机；导出/复制时会自动脱敏明显的密钥、URL 查询参数与长数字串。',
                ),
              ],
            ),
            const SettingsSectionLabel('自动填充（白名单，仅本机）'),
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              children: [
                _infoRow(context, '分类', '${env.category} · ${env.group}'),
                _infoRow(
                  context,
                  '时间',
                  (env.createdAt.toLocal().toIso8601String()),
                ),
                _infoRow(
                  context,
                  '构建',
                  'v${normalizeVersion(kAppVersion)} · $kAppBuildTag · ${meta['platform']}',
                ),
                _infoRow(
                  context,
                  '页面/动作',
                  '${meta['page']}${(meta['action'] as String).isEmpty ? '' : ' · ${meta['action']}'}',
                ),
                _infoRow(
                  context,
                  '连接/网络',
                  '${meta['connection_state']} · 最近请求提示 ${meta['network_hint']}',
                ),
                _infoRow(
                  context,
                  '最近操作',
                  '$recentOps 个（请求号 $recentReq 个；仅内存，无业务载荷）',
                ),
                if (widget.includeErrorContext)
                  _infoRow(context, '最近异常', '$errorCount 条摘要（仅类型/计数/页面）'),
              ],
            ),
            const SettingsSectionLabel('离线预览（默认不上传）'),
            SettingsCard(
              padding: const EdgeInsets.all(12),
              children: [
                const Text(
                  '反馈 JSON 预览',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                _previewBox(context, 'feedback_v23_preview', env.toPrettyJson()),
                const SizedBox(height: 10),
                const Text(
                  '故障单模板（含五分钟分诊）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                _previewBox(
                  context,
                  'feedback_v23_fault_preview',
                  env.faultTemplate,
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('feedback_v23_copy'),
                      onPressed: () => _copy(env),
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('复制反馈内容'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('feedback_v23_export'),
                      onPressed: () => _export(env),
                      icon: const Icon(Icons.save_alt_rounded, size: 18),
                      label: const Text('导出反馈文件'),
                    ),
                  ],
                ),
                if (_lastExportPath != null) ...[
                  const SizedBox(height: 8),
                  SelectableText(
                    '已导出：$_lastExportPath',
                    key: const ValueKey('feedback_v23_export_path'),
                    style: const TextStyle(fontSize: 12, height: 1.4),
                  ),
                ],
              ],
            ),
            const SettingsSectionLabel('家庭意见箱（可选，默认关闭）'),
            SettingsCard(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
              children: [
                SwitchListTile.adaptive(
                  key: const ValueKey('feedback_v23_inbox_switch'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('同时发送给家庭意见箱', style: TextStyle(fontSize: 13.5)),
                  subtitle: Text(
                    '默认关闭；开启后点击下方按钮才会发送（分类 + 正文 + 页面/动作/版本）',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                  value: _alsoInbox,
                  onChanged: (v) => setState(() {
                    _alsoInbox = v;
                    if (!v) {
                      _inboxState = '';
                      _inboxMessage = '';
                    }
                  }),
                ),
                if (_alsoInbox) ...[
                  const SizedBox(height: 6),
                  FilledButton.icon(
                    key: const ValueKey('feedback_v23_inbox_submit'),
                    onPressed: _inboxSending ? null : () => _sendToInbox(env),
                    icon: _inboxSending
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.inbox_outlined, size: 18),
                    label: Text(_inboxSending ? '正在发送…' : '发送给家庭意见箱'),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '将按意见箱四分类（当前：${env.group}）发送分类、脱敏正文、页面/动作/App 版本白名单字段；'
                    '不发送 API Key、原始 URL、聊天正文或账单明细。',
                    style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant),
                  ),
                  if (_inboxState.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      _inboxMessage,
                      key: const ValueKey('feedback_v23_inbox_status'),
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.45,
                        color: _inboxState == 'sent'
                            ? cs.primary
                            : (_inboxState == 'queued' ? cs.onSurfaceVariant : cs.error),
                      ),
                    ),
                  ],
                ],
              ],
            ),
            const SizedBox(height: 8),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 4),
              child: SettingsNote(
                '边界说明：首版反馈只在本机生成（离线可用），不自动上传、不自动截图（截图默认关闭）；'
                '请复制或导出后发给管理员。后续上传需本人确认可见范围与过期时间。',
              ),
            ),
          ],
        );
      },
    );
  }
}
