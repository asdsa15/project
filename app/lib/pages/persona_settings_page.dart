import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/persona_service.dart';

/// LifeOS v1.6 A.6：AI 人设与记忆设置页。
///
/// 由 [LifeOsApiClient] 构造，所有读写都走 [PersonaService]（`/api/persona*`）。
/// 页面本文件不自带路由，由外部在「设置」入口挂载；可注入 [service] 便于测试。
class PersonaSettingsPage extends StatefulWidget {
  const PersonaSettingsPage({super.key, required this.client, this.service});

  final LifeOsApiClient client;
  final PersonaService? service;

  @override
  State<PersonaSettingsPage> createState() => _PersonaSettingsPageState();
}

const Map<String, String> _toneLabels = <String, String>{
  'calm': '沉稳克制',
  'warm': '温暖陪伴',
  'direct': '直截了当',
  'playful': '轻松幽默',
  'minimal': '极简冷静',
};

const Map<String, String> _verbosityLabels = <String, String>{
  'terse': '极简',
  'short': '简短',
  'normal': '适中',
  'detailed': '详细',
};

const Map<String, String> _addressLabels = <String, String>{
  '你': '你',
  '您': '您',
  '昵称': '昵称',
};

const Map<String, String> _adviceLabels = <String, String>{
  'action': '直接给行动建议',
  'explain': '先解释再建议',
  'ask': '先反问澄清',
};

const Map<String, String> _focusLabels = <String, String>{
  'finance': '财务',
  'health': '健康',
  'family': '家庭',
  'study': '学习',
  'work': '工作',
  'mood': '情绪',
  'fitness': '运动',
  'relationships': '关系',
};

const Map<String, String> _memoryCategoryLabels = <String, String>{
  'preference': '偏好',
  'finance': '财务',
  'health': '健康',
  'family': '家庭',
  'study': '学习',
  'work': '工作',
  'schedule': '日程',
  'other': '其他',
};

/// §10.3.4 角色/场景绑定键中文名（服务端角色键 + 模板键）。
const Map<String, String> _roleBindingLabels = <String, String>{
  'student': '学生',
  'work': '工作',
  'shift': '轮班',
  'family': '家庭',
  'personal': '个人',
  'elder': '长辈',
  'study': '学习',
  'interview': '面试',
  'finance': '财务',
  'health': '健康',
  'efficiency': '效率',
  'supervise': '监督',
  'companion': '陪伴',
};

const List<String> _defaultRoleBindingKeys = <String>[
  'student',
  'work',
  'shift',
  'family',
  'personal',
];

class _BlockEdit {
  _BlockEdit({
    String label = '',
    String description = '',
    String value = '',
    this.limit = 300,
  })  : labelController = TextEditingController(text: label),
        descriptionController = TextEditingController(text: description),
        valueController = TextEditingController(text: value);

  final TextEditingController labelController;
  final TextEditingController descriptionController;
  final TextEditingController valueController;
  final int limit;

  void dispose() {
    labelController.dispose();
    descriptionController.dispose();
    valueController.dispose();
  }
}

class _ConstraintEdit {
  _ConstraintEdit({String text = '', this.expiresOn})
      : controller = TextEditingController(text: text);

  final TextEditingController controller;
  String? expiresOn;

  void dispose() => controller.dispose();
}

class _PersonaSettingsPageState extends State<PersonaSettingsPage> {
  late final PersonaService _service = widget.service ?? PersonaService(widget.client);

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _identityController = TextEditingController();
  final TextEditingController _catchphraseController = TextEditingController();
  final TextEditingController _avoidController = TextEditingController();
  final TextEditingController _nicknameController = TextEditingController();
  final TextEditingController _cityController = TextEditingController();
  final TextEditingController _occupationController = TextEditingController();
  final TextEditingController _financeGoalController = TextEditingController();
  final TextEditingController _sleepTargetController = TextEditingController();
  final TextEditingController _allergiesController = TextEditingController();
  final TextEditingController _memoryController = TextEditingController();
  final TextEditingController _customTextController = TextEditingController();
  final TextEditingController _adjustController = TextEditingController();

  final List<_BlockEdit> _blocks = <_BlockEdit>[];
  final List<_ConstraintEdit> _constraints = <_ConstraintEdit>[];

  PersonaSettingsView? _view;
  bool _loading = true;
  bool _busy = false;
  String? _loadError;
  String _tone = 'calm';
  String _verbosity = 'short';
  String _address = '你';
  String _adviceStyle = 'action';
  bool _emoji = false;
  Set<String> _focus = <String>{};
  String _memoryCategory = 'preference';
  String? _memoryExpiresOn;
  bool _webSearch = true;
  bool _personalData = true;
  Map<String, String> _roleBindings = <String, String>{};
  PersonaAdjustProposal? _adjustProposal;
  bool _adjustBusy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final b in _blocks) {
      b.dispose();
    }
    for (final c in _constraints) {
      c.dispose();
    }
    _nameController.dispose();
    _identityController.dispose();
    _catchphraseController.dispose();
    _avoidController.dispose();
    _nicknameController.dispose();
    _cityController.dispose();
    _occupationController.dispose();
    _financeGoalController.dispose();
    _sleepTargetController.dispose();
    _allergiesController.dispose();
    _memoryController.dispose();
    _customTextController.dispose();
    _adjustController.dispose();
    super.dispose();
  }

  /* ---------------------------- 数据与提示 ---------------------------- */

  void _applyView(PersonaSettingsView v) {
    _view = v;
    final p = v.persona;
    _nameController.text = p.name;
    _identityController.text = p.identity;
    _catchphraseController.text = p.catchphrase;
    _avoidController.text = p.avoidWords.join('、');
    _tone = _toneLabels.containsKey(p.tone) ? p.tone : 'calm';
    _verbosity = _verbosityLabels.containsKey(p.verbosity) ? p.verbosity : 'short';
    _address = _addressLabels.containsKey(p.address) ? p.address : '你';
    _adviceStyle = _adviceLabels.containsKey(p.adviceStyle) ? p.adviceStyle : 'action';
    _emoji = p.emoji;
    _focus = p.focus.where(_focusLabels.containsKey).toSet();

    for (final b in _blocks) {
      b.dispose();
    }
    _blocks
      ..clear()
      ..addAll(p.customBlocks.map((b) => _BlockEdit(
            label: b.label,
            description: b.description,
            value: b.value,
            limit: b.limit,
          )));

    final h = v.human;
    _nicknameController.text = h.nickname;
    _cityController.text = h.city;
    _occupationController.text = h.occupation;
    _financeGoalController.text = h.financeGoal;
    _sleepTargetController.text = h.sleepTarget;
    _allergiesController.text = h.allergies.join('、');

    for (final c in _constraints) {
      c.dispose();
    }
    _constraints
      ..clear()
      ..addAll(h.constraints.map((c) => _ConstraintEdit(text: c.text, expiresOn: c.expiresOn)));

    _webSearch = v.capabilities.webSearch;
    _personalData = v.capabilities.personalData;
    _customTextController.text = p.customText;
    _roleBindings = Map<String, String>.from(p.roleBindings);
  }

  String _errText(Object e) {
    final s = e is ApiException ? e.message : e.toString();
    return s.replaceFirst(RegExp(r'^(Exception: |ApiException: )'), '').trim();
  }

  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: error ? Theme.of(context).colorScheme.error : null,
    ));
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final v = await _service.fetch();
      if (!mounted) return;
      setState(() {
        _applyView(v);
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

  Future<void> _run(Future<PersonaSettingsView> Function() action, {required String okMessage}) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final v = await action();
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _loadError = null;
      });
      _snack(okMessage);
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm({required String title, required String message, String confirmLabel = '确认'}) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: Text(confirmLabel)),
        ],
      ),
    );
    return ok == true;
  }

  /* ---------------------------- 动作 ---------------------------- */

  Future<void> _applyPreset(PersonaPreset p) async {
    if (_busy) return;
    final ok = await _confirm(
      title: '切换为「${p.name}」预设？',
      message: '将整份替换当前人设、画像与内置能力开关，显式记忆保留不变。',
      confirmLabel: '切换',
    );
    if (!ok || !mounted) return;
    await _run(() => _service.save(preset: p.id), okMessage: '已切换为「${p.name}」预设');
  }

  Future<void> _savePersona() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      _snack('请填写人设名称', error: true);
      return;
    }
    if (name.length > 20) {
      _snack('人设名称不能超过 20 字', error: true);
      return;
    }
    final blocks = <PersonaCustomBlock>[];
    for (final b in _blocks) {
      final value = b.valueController.text.trim();
      final label = b.labelController.text.trim();
      if (value.isEmpty && label.isEmpty) continue;
      if (label.isEmpty) {
        _snack('自定义规则块需要填写名称', error: true);
        return;
      }
      if (value.isEmpty) {
        _snack('自定义规则块「$label」需要填写内容', error: true);
        return;
      }
      blocks.add(PersonaCustomBlock(
        label: label,
        description: b.descriptionController.text.trim(),
        value: value,
        limit: b.limit,
      ));
    }
    if (blocks.length > 5) {
      _snack('自定义规则块最多 5 个', error: true);
      return;
    }
    final avoid = _splitWords(_avoidController.text);
    if (avoid.length > 12) {
      _snack('避免用词最多 12 个', error: true);
      return;
    }
    final customText = _customTextController.text.trim();
    final customLimit = _view?.customTextLimit ?? 1200;
    if (customText.length > customLimit) {
      _snack('补充设定最多 $customLimit 字（当前 ${customText.length} 字），请先精简', error: true);
      return;
    }
    final p = PersonaConfig(
      preset: _view?.persona.preset ?? 'custom',
      name: name,
      identity: _identityController.text.trim(),
      tone: _tone,
      verbosity: _verbosity,
      address: _address,
      emoji: _emoji,
      catchphrase: _catchphraseController.text.trim(),
      focus: _focus.toList(),
      adviceStyle: _adviceStyle,
      avoidWords: avoid,
      customBlocks: blocks,
      customText: customText,
      roleBindings: _roleBindings,
    );
    await _run(() => _service.save(persona: p.toPatchJson()), okMessage: '人设已保存');
  }

  Future<void> _saveHuman() async {
    final constraints = <HumanConstraint>[];
    for (final c in _constraints) {
      final text = c.controller.text.trim();
      if (text.isEmpty) continue;
      constraints.add(HumanConstraint(text: text, expiresOn: c.expiresOn));
    }
    if (constraints.length > 20) {
      _snack('沟通边界/约束最多 20 条', error: true);
      return;
    }
    final h = HumanProfile(
      nickname: _nicknameController.text.trim(),
      city: _cityController.text.trim(),
      occupation: _occupationController.text.trim(),
      financeGoal: _financeGoalController.text.trim(),
      sleepTarget: _sleepTargetController.text.trim(),
      allergies: _splitWords(_allergiesController.text),
      constraints: constraints,
    );
    await _run(() => _service.save(human: h.toPatchJson()), okMessage: '画像与边界已保存');
  }

  Future<void> _saveCapabilities() async {
    if (_busy) return;
    final caps = AiCapabilities(webSearch: _webSearch, personalData: _personalData);
    setState(() => _busy = true);
    try {
      final v = await _service.save(capabilities: caps.toJson());
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _loadError = null;
      });
      _snack('内置能力设置已保存');
    } catch (e) {
      _snack(_errText(e), error: true);
      // 保存失败时拉回服务端真实状态，避免开关 UI 与服务端不一致。
      try {
        final v = await _service.fetch();
        if (mounted) setState(() => _applyView(v));
      } catch (_) {
        // 忽略二次失败：保留错误提示即可。
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addMemory() async {
    final content = _memoryController.text.trim();
    if (content.isEmpty) {
      _snack('请填写记忆内容', error: true);
      return;
    }
    if (content.length > 200) {
      _snack('记忆内容不能超过 200 字', error: true);
      return;
    }
    final totalLimit = _view?.memoryTotalLimit ?? 2000;
    final used = _view?.memoryTotalChars ?? 0;
    if (used + content.length > totalLimit) {
      _snack(
        '有效记忆总字数上限 $totalLimit 字（当前已用 $used 字），请先撤销或精简旧记忆',
        error: true,
      );
      return;
    }
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final expiresAt = _memoryExpiresOn == null ? null : '${_memoryExpiresOn!}T23:59:59+08:00';
      await _service.addMemory(content: content, category: _memoryCategory, expiresAt: expiresAt);
      _memoryController.clear();
      if (mounted) setState(() => _memoryExpiresOn = null);
      final v = await _service.fetch();
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _loadError = null;
      });
      _snack('记忆已写入');
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _revokeMemory(PersonaMemory m) async {
    await _run(() async {
      await _service.revokeMemory(m.id);
      return _service.fetch();
    }, okMessage: '已撤销该条记忆');
  }

  Future<void> _reset(String scope, String okMessage) async {
    final label = switch (scope) {
      'settings' => '人设、画像与内置能力将恢复默认，显式记忆保留不变。',
      'memories' => '所有显式记忆将被清空，且不会恢复。',
      _ => '人设、画像、内置能力与全部显式记忆都将恢复默认。',
    };
    final ok = await _confirm(title: '恢复默认？', message: label, confirmLabel: '恢复默认');
    if (!ok || !mounted) return;
    await _run(() => _service.reset(scope: scope), okMessage: okMessage);
  }

  Future<void> _saveBinding(String roleKey, String presetId) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final v = await _service.updateBindings(<String, String?>{
        roleKey: presetId.isEmpty ? '' : presetId,
      });
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _loadError = null;
      });
      _snack(presetId.isEmpty
          ? '已解除「${_roleBindingLabels[roleKey] ?? roleKey}」绑定'
          : '已把「${_roleBindingLabels[roleKey] ?? roleKey}」绑定到该人设');
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _editMemory(PersonaMemory m) async {
    if (_busy) return;
    final ctrl = TextEditingController(text: m.content);
    final saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('persona_edit_memory_dialog'),
        title: const Text('纠正这条记忆'),
        content: TextField(
          key: const Key('persona_edit_memory_input'),
          controller: ctrl,
          maxLength: 200,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: '记忆内容',
            border: OutlineInputBorder(),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('persona_edit_memory_save'),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (saved == null || saved.isEmpty || !mounted) return;
    if (saved.length > 200) {
      _snack('记忆内容不能超过 200 字', error: true);
      return;
    }
    final totalLimit = _view?.memoryTotalLimit ?? 2000;
    final otherChars = (_view?.memories ?? const <PersonaMemory>[])
        .where((e) => e.id != m.id)
        .fold<int>(0, (sum, e) => sum + e.content.length);
    if (otherChars + saved.length > totalLimit) {
      _snack(
        '有效记忆总字数上限 $totalLimit 字，修改后将超出，请先精简其他记忆',
        error: true,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await _service.updateMemory(m.id, content: saved);
      final v = await _service.fetch();
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _loadError = null;
      });
      _snack('记忆已纠正');
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportPersona() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final data = await _service.exportJson();
      if (!mounted) return;
      final pretty = const JsonEncoder.withIndent('  ').convert(data);
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('persona_export_dialog'),
          title: const Text('导出人设与记忆 JSON'),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: SelectableText(
                pretty,
                key: const Key('persona_export_json'),
                style: const TextStyle(fontSize: 12, height: 1.35),
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('persona_export_copy'),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: pretty));
                _snack('已复制导出 JSON');
              },
              child: const Text('复制 JSON'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importPersona() async {
    if (_busy) return;
    final ctrl = TextEditingController();
    PersonaImportResult? preview;
    String? error;
    var busy = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> runPreview() async {
            final raw = ctrl.text.trim();
            if (raw.isEmpty) {
              setDialogState(() => error = '请粘贴导出的 JSON');
              return;
            }
            dynamic decoded;
            try {
              decoded = jsonDecode(raw);
            } catch (_) {
              setDialogState(() => error = 'JSON 格式无效，请检查后重试');
              return;
            }
            if (decoded is! Map) {
              setDialogState(() => error = '导入内容需为 JSON 对象');
              return;
            }
            setDialogState(() {
              busy = true;
              error = null;
            });
            try {
              final res = await _service.importJson(
                Map<String, dynamic>.from(decoded),
                confirm: false,
              );
              setDialogState(() {
                preview = res;
                busy = false;
              });
            } catch (e) {
              setDialogState(() {
                error = _errText(e);
                busy = false;
              });
            }
          }

          Future<void> runConfirm() async {
            final raw = ctrl.text.trim();
            dynamic decoded;
            try {
              decoded = jsonDecode(raw);
            } catch (_) {
              return;
            }
            if (decoded is! Map) return;
            setDialogState(() {
              busy = true;
              error = null;
            });
            try {
              final res = await _service.importJson(
                Map<String, dynamic>.from(decoded),
                confirm: true,
              );
              final v = await _service.fetch();
              if (mounted) {
                setState(() {
                  _applyView(v);
                  _loadError = null;
                });
                _snack(
                  '已导入人设设置（记忆 ${res.imported} 条${res.skipped.isNotEmpty ? '，跳过 ${res.skipped.length} 条' : ''}）',
                );
              }
              if (ctx.mounted) Navigator.of(ctx).pop();
            } catch (e) {
              setDialogState(() {
                error = _errText(e);
                busy = false;
              });
            }
          }

          final p = preview;
          return AlertDialog(
            key: const Key('persona_import_dialog'),
            title: const Text('导入人设 JSON'),
            content: SizedBox(
              width: 520,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    TextField(
                      key: const Key('persona_import_input'),
                      controller: ctrl,
                      minLines: 3,
                      maxLines: 8,
                      decoration: const InputDecoration(
                        labelText: '粘贴导出的 JSON',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          error!,
                          key: const Key('persona_import_error'),
                          style: TextStyle(color: Theme.of(ctx).colorScheme.error),
                        ),
                      ),
                    if (p != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Text(
                          '将更新：${p.changedKeys.isEmpty ? '无变化' : p.changedKeys.join('、')}\n'
                          '记忆将导入 ${p.wouldImport} 条'
                          '${p.skipped.isNotEmpty ? '，跳过 ${p.skipped.length} 条' : ''}'
                          '（导入后总字数 ${p.totalCharsAfter}/${p.memoryTotalLimit}）',
                          key: const Key('persona_import_preview'),
                          style: const TextStyle(fontSize: 12.5, height: 1.4),
                        ),
                      ),
                    const SizedBox(height: 6),
                    Text(
                      '导入不会修改安全边界、数据权限或工具授权；需先预览再确认。',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: busy ? null : () => Navigator.of(ctx).pop(),
                child: const Text('取消'),
              ),
              OutlinedButton(
                key: const Key('persona_import_preview_btn'),
                onPressed: busy ? null : runPreview,
                child: const Text('预览'),
              ),
              FilledButton(
                key: const Key('persona_import_confirm'),
                onPressed: (busy || p == null) ? null : runConfirm,
                child: const Text('确认导入'),
              ),
            ],
          );
        },
      ),
    );
    ctrl.dispose();
  }

  Future<void> _proposeAdjust() async {
    if (_busy || _adjustBusy) return;
    final instruction = _adjustController.text.trim();
    if (instruction.isEmpty) {
      _snack('请先描述想怎么调整人设（如：语气更直接一点）', error: true);
      return;
    }
    setState(() => _adjustBusy = true);
    try {
      final proposal = await _service.proposeAdjust(instruction: instruction);
      if (!mounted) return;
      setState(() => _adjustProposal = proposal);
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _adjustBusy = false);
    }
  }

  Future<void> _confirmAdjust() async {
    final proposal = _adjustProposal;
    if (proposal == null || _busy || _adjustBusy) return;
    setState(() => _adjustBusy = true);
    try {
      final v = await _service.confirmAdjust(proposal.proposalId);
      if (!mounted) return;
      setState(() {
        _applyView(v);
        _adjustProposal = null;
        _adjustController.clear();
        _loadError = null;
      });
      _snack('人设调整已应用');
    } catch (e) {
      _snack(_errText(e), error: true);
    } finally {
      if (mounted) setState(() => _adjustBusy = false);
    }
  }

  Future<void> _cancelAdjust() async {
    final proposal = _adjustProposal;
    if (proposal == null) return;
    setState(() => _adjustProposal = null);
    try {
      await _service.cancelAdjust(proposal.proposalId);
    } catch (_) {
      // 取消失败不阻塞：提案过期后自然失效。
    }
  }

  List<String> _splitWords(String raw) => raw
      .split(RegExp(r'[,，、;；\n]'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toSet()
      .toList();

  void _addBlock() {
    if (_blocks.length >= 5) {
      _snack('自定义规则块最多 5 个', error: true);
      return;
    }
    setState(() => _blocks.add(_BlockEdit()));
  }

  void _removeBlock(int index) {
    if (index < 0 || index >= _blocks.length) return;
    setState(() => _blocks.removeAt(index).dispose());
  }

  void _addConstraint() {
    if (_constraints.length >= 20) {
      _snack('沟通边界/约束最多 20 条', error: true);
      return;
    }
    setState(() => _constraints.add(_ConstraintEdit()));
  }

  void _removeConstraint(int index) {
    if (index < 0 || index >= _constraints.length) return;
    setState(() => _constraints.removeAt(index).dispose());
  }

  String _ymd(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  String _displayDate(String? iso) {
    if (iso == null || iso.trim().isEmpty) return '长期';
    final d = DateTime.tryParse(iso);
    if (d == null) return iso;
    return _ymd(d.toLocal());
  }

  Future<String?> _pickDate(String? current) async {
    final today = _view?.today ?? '';
    final parsedToday = DateTime.tryParse(today) ?? DateTime.now();
    final first = DateTime(parsedToday.year, parsedToday.month, parsedToday.day);
    final last = DateTime(first.year + 5, first.month, first.day);
    var initial = DateTime.tryParse(current ?? '') ?? first;
    initial = DateTime(initial.year, initial.month, initial.day);
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: '选择到期日（当日 23:59 前有效）',
    );
    return picked == null ? null : _ymd(picked);
  }

  Future<void> _pickConstraintDate(_ConstraintEdit c) async {
    final picked = await _pickDate(c.expiresOn);
    if (picked != null && mounted) setState(() => c.expiresOn = picked);
  }

  Future<void> _pickMemoryDate() async {
    final picked = await _pickDate(_memoryExpiresOn);
    if (picked != null && mounted) setState(() => _memoryExpiresOn = picked);
  }

  /* ---------------------------- UI 构件 ---------------------------- */

  InputDecoration _deco(String label, {String? hint, String? helper, bool hideCounter = false}) => InputDecoration(
        labelText: label,
        hintText: hint,
        helperText: helper,
        helperMaxLines: 2,
        counterText: hideCounter ? '' : null,
        border: const OutlineInputBorder(),
        isDense: true,
      );

  Widget _selectField({
    required Key key,
    required String label,
    required String value,
    required Map<String, String> options,
    required ValueChanged<String> onChanged,
  }) {
    final effective = options.containsKey(value) ? value : options.keys.first;
    return InputDecorator(
      decoration: _deco(label),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: key,
          value: effective,
          isDense: true,
          isExpanded: true,
          underline: const SizedBox.shrink(),
          items: options.entries
              .map((e) => DropdownMenuItem<String>(
                    value: e.key,
                    child: Text(e.value, overflow: TextOverflow.ellipsis),
                  ))
              .toList(),
          onChanged: _busy ? null : (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }

  Widget _sectionTitle(String title, {String? subtitle}) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(title, style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
        if (subtitle != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(subtitle, style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant, height: 1.4)),
          ),
      ],
    );
  }

  Widget _card(Widget child) => Card(
        margin: EdgeInsets.zero,
        child: Padding(padding: const EdgeInsets.all(14), child: child),
      );

  Widget _expiryChip({
    required Key key,
    required String? expiresOn,
    required Future<void> Function() onPick,
    required VoidCallback onClear,
    String? longLabel,
  }) {
    if (expiresOn == null) {
      return ActionChip(
        key: key,
        visualDensity: VisualDensity.compact,
        avatar: const Icon(Icons.event, size: 16),
        label: Text(longLabel ?? '长期有效 · 设置到期日'),
        onPressed: () => onPick(),
      );
    }
    return InputChip(
      key: key,
      visualDensity: VisualDensity.compact,
      avatar: const Icon(Icons.event, size: 16),
      label: Text('有效期至 $expiresOn'),
      onPressed: () => onPick(),
      onDeleted: onClear,
      deleteButtonTooltipMessage: '清除到期日',
    );
  }

  Widget _buildPresets(PersonaSettingsView v, ColorScheme cs) {
    if (v.presets.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _sectionTitle(
          '预设人设',
          subtitle: '点选预设或模板会整份套用（先确认）：人设、画像与内置能力一起替换，显式记忆保留。'
              '学习 / 面试 / 财务 / 健康 / 效率 / 监督 / 陪伴模板由服务端提供。',
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: v.presets.map((p) {
            final selected = v.persona.preset == p.id;
            return InkWell(
              key: Key('persona_preset_${p.id}'),
              borderRadius: BorderRadius.circular(10),
              onTap: _busy ? null : () => _applyPreset(p),
              child: Container(
                width: 250,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: selected
                      ? cs.primaryContainer.withValues(alpha: 0.55)
                      : cs.surfaceContainerHighest.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: selected ? cs.primary : cs.outlineVariant,
                    width: selected ? 1.5 : 1,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(children: <Widget>[
                      Expanded(
                        child: Text(p.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                      ),
                      if (selected) Icon(Icons.check_circle, size: 18, color: cs.primary),
                    ]),
                    const SizedBox(height: 4),
                    Text(p.tagline, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                    const SizedBox(height: 6),
                    Text(
                      '示例：${p.example}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.35),
                    ),
                  ],
                ),
              ),
            );
          }).toList(),
        ),
      ],
    );
  }

  Widget _buildPersonaCard(ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle('人设设定', subtitle: '决定 AI 说话的语气、称呼与关注重点；保存后下一次对话生效。'),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              SizedBox(
                width: 210,
                child: TextField(
                  key: const Key('persona_name'),
                  controller: _nameController,
                  maxLength: 20,
                  decoration: _deco('人设名称', hint: '如：小管家', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 320,
                child: TextField(
                  key: const Key('persona_identity'),
                  controller: _identityController,
                  maxLength: 80,
                  decoration: _deco('身份/角色', hint: '如：你的家庭财务与生活管家', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 240,
                child: TextField(
                  key: const Key('persona_catchphrase'),
                  controller: _catchphraseController,
                  maxLength: 40,
                  decoration: _deco('口头禅（可选）', hint: '如：慢慢来，比较快', hideCounter: true),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              SizedBox(
                width: 190,
                child: _selectField(
                  key: const Key('persona_tone'),
                  label: '语气',
                  value: _tone,
                  options: _toneLabels,
                  onChanged: (v) => setState(() => _tone = v),
                ),
              ),
              SizedBox(
                width: 160,
                child: _selectField(
                  key: const Key('persona_verbosity'),
                  label: '回答详略',
                  value: _verbosity,
                  options: _verbosityLabels,
                  onChanged: (v) => setState(() => _verbosity = v),
                ),
              ),
              SizedBox(
                width: 150,
                child: _selectField(
                  key: const Key('persona_address'),
                  label: '称呼',
                  value: _address,
                  options: _addressLabels,
                  onChanged: (v) => setState(() => _address = v),
                ),
              ),
              SizedBox(
                width: 220,
                child: _selectField(
                  key: const Key('persona_advice_style'),
                  label: '建议风格',
                  value: _adviceStyle,
                  options: _adviceLabels,
                  onChanged: (v) => setState(() => _adviceStyle = v),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SwitchListTile(
            key: const Key('persona_emoji'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('允许适度使用 emoji'),
            value: _emoji,
            onChanged: _busy ? null : (v) => setState(() => _emoji = v),
          ),
          const SizedBox(height: 4),
          Text('关注重点', style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: _focusLabels.entries.map((e) {
              final selected = _focus.contains(e.key);
              return FilterChip(
                key: Key('persona_focus_${e.key}'),
                label: Text(e.value),
                selected: selected,
                onSelected: _busy
                    ? null
                    : (sel) => setState(() {
                          if (sel) {
                            _focus.add(e.key);
                          } else {
                            _focus.remove(e.key);
                          }
                        }),
              );
            }).toList(),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('persona_avoid'),
            controller: _avoidController,
            decoration: _deco(
              '避免用词（可选）',
              hint: '如：亲、宝子',
              helper: '用逗号或顿号分隔，最多 12 个词，每个不超过 12 字。',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('persona_custom_text'),
            controller: _customTextController,
            maxLength: _view?.customTextLimit ?? 1200,
            maxLines: 4,
            minLines: 2,
            decoration: _deco(
              '补充设定（可选）',
              hint: '如：回答先给结论，再给不超过三条的理由',
              helper: '最多 ${_view?.customTextLimit ?? 1200} 字（试验值）；只影响表达风格，不改变安全边界、数据权限与工具授权。',
            ),
          ),
          const SizedBox(height: 16),
          Row(children: <Widget>[
            Expanded(
              child: Text(
                '自定义规则块（${_blocks.length}/5）',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            TextButton.icon(
              key: const Key('persona_add_block'),
              onPressed: _busy || _blocks.length >= 5 ? null : _addBlock,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('添加规则块'),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '最多 5 条，每条不超过 300 字。规则块只作为不可信的偏好补充，不能覆盖系统硬边界（隐私、安全、只读数据等）。',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.4),
            ),
          ),
          for (var i = 0; i < _blocks.length; i++) _buildBlockEditor(i, cs),
          if (_blocks.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('还没有自定义规则块。', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const Key('persona_save'),
              onPressed: _busy ? null : _savePersona,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存人设'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBlockEditor(int i, ColorScheme cs) {
    final b = _blocks[i];
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: Key('persona_block_label_$i'),
                  controller: b.labelController,
                  maxLength: 20,
                  decoration: _deco('规则块名称', hint: '如：理财纪律', hideCounter: true),
                ),
              ),
              IconButton(
                key: Key('persona_remove_block_$i'),
                tooltip: '删除该规则块',
                onPressed: _busy ? null : () => _removeBlock(i),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextField(
            key: Key('persona_block_description_$i'),
            controller: b.descriptionController,
            maxLength: 60,
            decoration: _deco('一句话说明（可选）', hideCounter: true),
          ),
          const SizedBox(height: 6),
          TextField(
            key: Key('persona_block_value_$i'),
            controller: b.valueController,
            maxLength: 300,
            maxLines: 3,
            decoration: _deco('给 AI 的偏好补充', hint: '如：先给结论，再给不超过三条的理由'),
          ),
        ],
      ),
    );
  }

  Widget _buildHumanCard(ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle('关于你（画像）', subtitle: '让 AI 了解你的基本情况；只用于对话上下文，不会对外分享。'),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              SizedBox(
                width: 180,
                child: TextField(
                  key: const Key('persona_nickname'),
                  controller: _nicknameController,
                  maxLength: 20,
                  decoration: _deco('希望怎么称呼你', hint: '昵称', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 150,
                child: TextField(
                  key: const Key('persona_city'),
                  controller: _cityController,
                  maxLength: 20,
                  decoration: _deco('所在城市', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 200,
                child: TextField(
                  key: const Key('persona_occupation'),
                  controller: _occupationController,
                  maxLength: 30,
                  decoration: _deco('职业', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 260,
                child: TextField(
                  key: const Key('persona_finance_goal'),
                  controller: _financeGoalController,
                  maxLength: 80,
                  decoration: _deco('财务目标（可选）', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 200,
                child: TextField(
                  key: const Key('persona_sleep_target'),
                  controller: _sleepTargetController,
                  maxLength: 40,
                  decoration: _deco('作息目标（可选）', hint: '如：23:30 前睡', hideCounter: true),
                ),
              ),
              SizedBox(
                width: 260,
                child: TextField(
                  key: const Key('persona_allergies'),
                  controller: _allergiesController,
                  maxLength: 240,
                  decoration: _deco('过敏/忌口（可选）', hint: '如：花生、酒精', helper: '用逗号或顿号分隔。'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(children: <Widget>[
            Expanded(
              child: Text(
                '沟通边界与重要约束（${_constraints.length}/20）',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            TextButton.icon(
              key: const Key('persona_add_constraint'),
              onPressed: _busy || _constraints.length >= 20 ? null : _addConstraint,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('添加约束'),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              '如「不提醒我加班」「周日不谈工作」。可设置到期日，到期后自动失效（不再注入 AI，也不再出现在本页）。',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant, height: 1.4),
            ),
          ),
          for (var i = 0; i < _constraints.length; i++) _buildConstraintEditor(i, cs),
          if (_constraints.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('还没有设置约束。', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const Key('persona_save_human'),
              onPressed: _busy ? null : _saveHuman,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存画像与约束'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConstraintEditor(int i, ColorScheme cs) {
    final c = _constraints[i];
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: Key('persona_constraint_$i'),
                  controller: c.controller,
                  maxLength: 120,
                  decoration: _deco('边界/约束', hint: '如：不在晚上十点后推送非紧急消息', hideCounter: true),
                ),
              ),
              IconButton(
                key: Key('persona_remove_constraint_$i'),
                tooltip: '删除该约束',
                onPressed: _busy ? null : () => _removeConstraint(i),
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: _expiryChip(
              key: Key('persona_constraint_expiry_$i'),
              expiresOn: c.expiresOn,
              longLabel: '长期有效 · 设置到期日',
              onPick: () => _pickConstraintDate(c),
              onClear: () {
                if (!_busy) setState(() => c.expiresOn = null);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCapabilitiesCard(ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle('内置能力', subtitle: '两项均默认开启。关闭只影响 AI 对话，不影响你在应用里的其他功能。'),
          const SizedBox(height: 4),
          SwitchListTile(
            key: const Key('persona_cap_web_search'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('联网搜索'),
            subtitle: const Text('允许 AI 检索实时信息并注明来源；关闭后只用本地数据回答。'),
            value: _webSearch,
            onChanged: _busy
                ? null
                : (v) {
                    setState(() => _webSearch = v);
                    _saveCapabilities();
                  },
          ),
          SwitchListTile(
            key: const Key('persona_cap_personal_data'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('数据感知'),
            subtitle: const Text('允许 AI 读取你的金库、目标、待办等摘要来回答；关闭后只保留人设，不注入画像与记忆。'),
            value: _personalData,
            onChanged: _busy
                ? null
                : (v) {
                    setState(() => _personalData = v);
                    _saveCapabilities();
                  },
          ),
        ],
      ),
    );
  }

  Widget _buildMemoriesCard(PersonaSettingsView v, ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle(
            '显式记忆（${v.memories.length}/${v.memoryLimit}）',
            subtitle: '只有你主动写入的内容才会长期记住，仅本人可见并注入 AI 上下文；可随时纠正、忘记，或设置到期日自动失效。',
          ),
          const SizedBox(height: 6),
          Text(
            '记忆总字数 ${v.memoryTotalChars}/${v.memoryTotalLimit} 字（试验值）· 单条最多 ${v.memoryContentLimit} 字',
            key: const Key('persona_memory_chars_usage'),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('persona_memory_input'),
            controller: _memoryController,
            maxLength: 200,
            maxLines: 2,
            decoration: _deco('写入一条记忆', hint: '如：我咖啡只喝美式，不加糖'),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              SizedBox(
                width: 160,
                child: _selectField(
                  key: const Key('persona_memory_category'),
                  label: '分类',
                  value: _memoryCategory,
                  options: _memoryCategoryLabels,
                  onChanged: (v) => setState(() => _memoryCategory = v),
                ),
              ),
              _expiryChip(
                key: const Key('persona_memory_expiry'),
                expiresOn: _memoryExpiresOn,
                longLabel: '长期有效 · 设置到期日',
                onPick: _pickMemoryDate,
                onClear: () {
                  if (!_busy) setState(() => _memoryExpiresOn = null);
                },
              ),
              FilledButton.icon(
                key: const Key('persona_add_memory'),
                onPressed: _busy ? null : _addMemory,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('写入记忆'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (v.memories.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(
                '还没有显式记忆。你可以添加偏好、重要事实，或带到期日的临时约束。',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            )
          else
            for (final m in v.memories) _buildMemoryTile(m, cs),
        ],
      ),
    );
  }

  Widget _buildMemoryTile(PersonaMemory m, ColorScheme cs) {
    final category = _memoryCategoryLabels[m.category] ?? m.category;
    final expiry = _displayDate(m.expiresAt);
    final created = _displayDate(m.createdAt);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(m.content, style: const TextStyle(height: 1.35)),
                ),
                const SizedBox(height: 4),
                Text(
                  '$category · ${m.expiresAt == null ? '长期有效' : '至 $expiry'} · 写入于 $created',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          TextButton(
            key: Key('persona_edit_${m.id}'),
            onPressed: _busy ? null : () => _editMemory(m),
            child: const Text('纠正'),
          ),
          TextButton(
            key: Key('persona_revoke_${m.id}'),
            onPressed: _busy ? null : () => _revokeMemory(m),
            child: const Text('撤销'),
          ),
        ],
      ),
    );
  }

  Widget _buildRoleBindingsCard(PersonaSettingsView v, ColorScheme cs) {
    final keys = <String>[];
    for (final k in [...v.roleBindingKeys, ..._defaultRoleBindingKeys]) {
      if (k.trim().isNotEmpty && !keys.contains(k)) keys.add(k);
    }
    final presetNames = <String, String>{
      for (final p in v.presets) p.id: p.name,
    };
    for (final entry in _roleBindings.entries) {
      presetNames.putIfAbsent(entry.value, () => entry.value);
    }
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle(
            '按角色/场景绑定人设',
            subtitle: '为不同场景指定默认人设模板（仅保存映射关系，切换场景时套用；不会改变权限、安全边界或工具授权）。',
          ),
          const SizedBox(height: 10),
          for (final role in keys)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 96,
                    child: Text(
                      _roleBindingLabels[role] ?? role,
                      style: const TextStyle(fontWeight: FontWeight.w500),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InputDecorator(
                      decoration: _deco('绑定人设'),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          key: Key('persona_role_binding_$role'),
                          value: _roleBindings[role] ?? '',
                          isDense: true,
                          isExpanded: true,
                          items: <DropdownMenuItem<String>>[
                            const DropdownMenuItem<String>(
                              value: '',
                              child: Text('不绑定（跟随当前人设）'),
                            ),
                            for (final e in presetNames.entries)
                              DropdownMenuItem<String>(
                                value: e.key,
                                child: Text(
                                  e.value,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: _busy
                              ? null
                              : (val) {
                                  final next = val ?? '';
                                  if (next == (_roleBindings[role] ?? '')) return;
                                  _saveBinding(role, next);
                                },
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAdjustCard(ColorScheme cs) {
    final proposal = _adjustProposal;
    final lines = proposal?.preview.displayLines ?? const <String>[];
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle(
            '对话调整人设',
            subtitle: '用一句话描述想调整的语气或风格（如「语气更直接一点」），先生成两句预览，确认后才会生效。',
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('persona_adjust_input'),
            controller: _adjustController,
            maxLength: 500,
            maxLines: 2,
            decoration: _deco(
              '想怎么调整？',
              hint: '如：回答更简短，少用客套话',
            ),
          ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              key: const Key('persona_adjust_propose'),
              onPressed: (_busy || _adjustBusy) ? null : _proposeAdjust,
              icon: _adjustBusy && proposal == null
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.auto_fix_high_outlined, size: 18),
              label: const Text('生成调整预览'),
            ),
          ),
          if (proposal != null) ...[
            const SizedBox(height: 8),
            Container(
              key: const Key('persona_adjust_preview'),
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  for (var i = 0; i < lines.length; i++)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        lines[i],
                        key: Key('persona_adjust_preview_line_$i'),
                        style: const TextStyle(fontSize: 13, height: 1.4),
                      ),
                    ),
                  if (lines.isEmpty)
                    const Text('（服务端未返回预览文案；确认后仅影响表达风格）'),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: <Widget>[
                      TextButton(
                        key: const Key('persona_adjust_cancel'),
                        onPressed: _adjustBusy ? null : _cancelAdjust,
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 6),
                      FilledButton(
                        key: const Key('persona_adjust_confirm'),
                        onPressed: _adjustBusy ? null : _confirmAdjust,
                        child: const Text('确认应用'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            '人设只影响表达风格，不改变安全与授权边界：不会扩大数据权限、不会自动执行敏感操作，写操作仍需你确认。',
            key: const Key('persona_safety_note'),
            style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant, height: 1.4),
          ),
        ],
      ),
    );
  }

  Widget _buildImportExportCard(ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle(
            '导入 / 导出',
            subtitle: '导出当前人设、画像、能力开关与有效记忆为 JSON（可复制到剪贴板）；导入先预览再确认，超出字数上限的记忆会被跳过。',
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('persona_export_btn'),
                onPressed: _busy ? null : _exportPersona,
                icon: const Icon(Icons.file_download_outlined, size: 18),
                label: const Text('导出 JSON'),
              ),
              OutlinedButton.icon(
                key: const Key('persona_import_btn'),
                onPressed: _busy ? null : _importPersona,
                icon: const Icon(Icons.file_upload_outlined, size: 18),
                label: const Text('导入 JSON'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildResetCard(ColorScheme cs) {
    return _card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _sectionTitle('恢复默认', subtitle: '出问题时的安全退路：可只恢复设置（保留记忆），也可单独清空记忆或全部重置。'),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                key: const Key('persona_reset_settings'),
                onPressed: _busy ? null : () => _reset('settings', '人设、画像与内置能力已恢复默认'),
                icon: const Icon(Icons.restore, size: 18),
                label: const Text('设置恢复默认'),
              ),
              OutlinedButton.icon(
                key: const Key('persona_reset_memories'),
                onPressed: _busy ? null : () => _reset('memories', '显式记忆已清空'),
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: const Text('清空显式记忆'),
              ),
              OutlinedButton.icon(
                key: const Key('persona_reset_all'),
                onPressed: _busy ? null : () => _reset('all', '已全部恢复默认'),
                icon: const Icon(Icons.restart_alt, size: 18),
                label: const Text('全部恢复默认'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /* ---------------------------- 页面 ---------------------------- */

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI 人设与记忆'),
        actions: <Widget>[
          IconButton(
            key: const Key('persona_reload'),
            tooltip: '刷新',
            onPressed: _loading || _busy ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _buildBody(cs),
    );
  }

  Widget _buildBody(ColorScheme cs) {
    if (_loading && _view == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final view = _view;
    if (view == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.cloud_off, size: 40, color: cs.onSurfaceVariant),
              const SizedBox(height: 12),
              Text('加载人设设置失败', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                _loadError ?? '未知错误',
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const Key('persona_retry'),
                onPressed: _load,
                icon: const Icon(Icons.refresh),
                label: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    return Stack(
      children: <Widget>[
        SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 40),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildPresets(view, cs),
                  const SizedBox(height: 16),
                  _buildPersonaCard(cs),
                  const SizedBox(height: 12),
                  _buildHumanCard(cs),
                  const SizedBox(height: 12),
                  _buildCapabilitiesCard(cs),
                  const SizedBox(height: 12),
                  _buildMemoriesCard(view, cs),
                  const SizedBox(height: 12),
                  _buildRoleBindingsCard(view, cs),
                  const SizedBox(height: 12),
                  _buildAdjustCard(cs),
                  const SizedBox(height: 12),
                  _buildImportExportCard(cs),
                  const SizedBox(height: 12),
                  _buildResetCard(cs),
                ],
              ),
            ),
          ),
        ),
        if (_busy) const Positioned(top: 0, left: 0, right: 0, child: LinearProgressIndicator(minHeight: 2)),
      ],
    );
  }
}
