import 'package:flutter/material.dart';

/// 「对话设置」面板：联网搜索 / 个人数据感知偏好（默认开启）+ 回复样式（文档/气泡）+ 通往模型与连接设置。
class ChatSettingsSheet extends StatefulWidget {
  final bool webSearch;
  final bool usePersonalData;
  /// true = 文档模式（AI 回复无气泡铺满宽度）；false = 气泡模式。
  final bool docMode;
  final ValueChanged<bool> onWebSearchChanged;
  final ValueChanged<bool> onPersonalDataChanged;
  final ValueChanged<bool>? onDocModeChanged;
  final VoidCallback onOpenModelSettings;

  /// v1.8.1：会话参数 —— 温度（精准 0.2 / 平衡 0.7 / 创意 1.0）与上下文轮数。
  final double temperature;
  final int historyRounds;
  final ValueChanged<double>? onTemperatureChanged;
  final ValueChanged<int>? onHistoryRoundsChanged;

  /// v1.8.1：人设与系统提示词入口（复用既有「AI 人设与记忆」页）。
  final VoidCallback? onOpenPersona;

  const ChatSettingsSheet({
    super.key,
    required this.webSearch,
    required this.usePersonalData,
    this.docMode = true,
    required this.onWebSearchChanged,
    required this.onPersonalDataChanged,
    this.onDocModeChanged,
    required this.onOpenModelSettings,
    this.temperature = 0.7,
    this.historyRounds = 10,
    this.onTemperatureChanged,
    this.onHistoryRoundsChanged,
    this.onOpenPersona,
  });

  @override
  State<ChatSettingsSheet> createState() => _ChatSettingsSheetState();
}

class _ChatSettingsSheetState extends State<ChatSettingsSheet> {
  late bool _webSearch;
  late bool _usePersonalData;
  late bool _docMode;
  late double _temperature;
  late int _historyRounds;

  @override
  void initState() {
    super.initState();
    _webSearch = widget.webSearch;
    _usePersonalData = widget.usePersonalData;
    _docMode = widget.docMode;
    _temperature = widget.temperature;
    _historyRounds = widget.historyRounds;
  }

  Widget _choiceChip({
    required Key key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ChoiceChip(
      key: key,
      label: Text(label),
      selected: selected,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      showCheckmark: false,
      onSelected: (_) => onTap(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
        key: const ValueKey('ai-chat-settings-sheet'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Text('对话设置', style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          ),
          SwitchListTile(
            key: const ValueKey('ai-pref-web-search'),
            secondary: Icon(Icons.public_rounded, color: cs.onSurfaceVariant),
            title: const Text('联网搜索'),
            subtitle: const Text('需要时参考实时结果并标注来源；搜索不可用时仍由模型用自身知识回答'),
            value: _webSearch,
            onChanged: (v) {
              setState(() => _webSearch = v);
              widget.onWebSearchChanged(v);
            },
          ),
          SwitchListTile(
            key: const ValueKey('ai-pref-personal-data'),
            secondary: Icon(Icons.person_search_outlined, color: cs.onSurfaceVariant),
            title: const Text('个人数据感知'),
            subtitle: const Text('允许读取你的账本 / 待办 / 课表生成回答（数据本身不会进入搜索词）'),
            value: _usePersonalData,
            onChanged: (v) {
              setState(() => _usePersonalData = v);
              widget.onPersonalDataChanged(v);
            },
          ),
          SwitchListTile(
            key: const ValueKey('ai-pref-doc-mode'),
            secondary: Icon(Icons.article_outlined, color: cs.onSurfaceVariant),
            title: const Text('文档模式'),
            subtitle: const Text('AI 回复铺满宽度、无气泡；关闭后使用气泡样式'),
            value: _docMode,
            onChanged: (v) {
              setState(() => _docMode = v);
              widget.onDocModeChanged?.call(v);
            },
          ),
          if (widget.onOpenPersona != null)
            ListTile(
              key: const ValueKey('ai-settings-persona'),
              leading: Icon(Icons.auto_awesome_outlined, color: cs.onSurfaceVariant),
              title: const Text('人设与系统提示词'),
              subtitle: const Text('切换 AI 人设、记忆与系统提示词'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: widget.onOpenPersona,
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 2),
            child: Text('回复温度', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                _choiceChip(
                  key: const ValueKey('ai-temp-precise'),
                  label: '精准 0.2',
                  selected: (_temperature - 0.2).abs() < 0.01,
                  onTap: () {
                    setState(() => _temperature = 0.2);
                    widget.onTemperatureChanged?.call(0.2);
                  },
                ),
                _choiceChip(
                  key: const ValueKey('ai-temp-balanced'),
                  label: '平衡 0.7',
                  selected: (_temperature - 0.7).abs() < 0.01,
                  onTap: () {
                    setState(() => _temperature = 0.7);
                    widget.onTemperatureChanged?.call(0.7);
                  },
                ),
                _choiceChip(
                  key: const ValueKey('ai-temp-creative'),
                  label: '创意 1.0',
                  selected: (_temperature - 1.0).abs() < 0.01,
                  onTap: () {
                    setState(() => _temperature = 1.0);
                    widget.onTemperatureChanged?.call(1.0);
                  },
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 2),
            child: Text('上下文轮数', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: cs.onSurfaceVariant)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final rounds in const <int>[5, 10, 20])
                  _choiceChip(
                    key: ValueKey('ai-rounds-$rounds'),
                    label: '$rounds 轮',
                    selected: _historyRounds == rounds,
                    onTap: () {
                      setState(() => _historyRounds = rounds);
                      widget.onHistoryRoundsChanged?.call(rounds);
                    },
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Divider(height: 1, color: cs.outlineVariant.withValues(alpha: 0.4)),
          ListTile(
            key: const ValueKey('ai-chat-settings'),
            leading: Icon(Icons.tune_rounded, color: cs.onSurfaceVariant),
            title: const Text('模型与连接设置'),
            subtitle: const Text('Base URL / API Key / 模型与预览'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: widget.onOpenModelSettings,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 6, 20, 14),
            child: Text(
              '以上偏好只保存在本机',
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant.withValues(alpha: 0.85)),
            ),
          ),
        ],
        ),
      ),
    );
  }
}
