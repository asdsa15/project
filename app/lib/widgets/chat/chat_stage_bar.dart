import 'package:flutter/material.dart';

import '../../utils/chat_format.dart';

/// 流式阶段状态条：思考 / 检索 / 读取 / 规划 / 生成，可展开查看本轮过程（搜索词、命中的数据域等）。
class ChatStageBar extends StatefulWidget {
  final ChatPhase phase;

  /// 覆盖默认阶段文案（服务端 status 原文或本地更具体的描述）。
  final String? message;

  /// 本轮过程细节（已用工具、搜索词、命中数据域等），为空时不显示展开按钮。
  final List<String> details;

  const ChatStageBar({
    super.key,
    required this.phase,
    this.message,
    this.details = const [],
  });

  @override
  State<ChatStageBar> createState() => _ChatStageBarState();
}

class _ChatStageBarState extends State<ChatStageBar> {
  bool _expanded = false;

  static const _icons = <ChatPhase, IconData>{
    ChatPhase.thinking: Icons.psychology_outlined,
    ChatPhase.searching: Icons.travel_explore_rounded,
    ChatPhase.reading: Icons.menu_book_outlined,
    ChatPhase.planning: Icons.auto_awesome_outlined,
    ChatPhase.generating: Icons.edit_note_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final label = (widget.message != null && widget.message!.trim().isNotEmpty)
        ? widget.message!.trim()
        : aiChatPhaseLabel(widget.phase);
    final hasDetails = widget.details.isNotEmpty;
    return Container(
      key: const ValueKey('ai-stage-bar'),
      margin: const EdgeInsets.only(bottom: 6),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: const ValueKey('ai-stage-toggle'),
            borderRadius: BorderRadius.circular(10),
            onTap: hasDetails ? () => setState(() => _expanded = !_expanded) : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Icon(_icons[widget.phase] ?? Icons.psychology_outlined, size: 15, color: cs.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant, fontWeight: FontWeight.w500),
                    ),
                  ),
                  if (hasDetails) ...[
                    const SizedBox(width: 6),
                    Text(
                      _expanded ? '收起' : '过程 ${widget.details.length}',
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant.withValues(alpha: 0.85)),
                    ),
                    Icon(_expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 17, color: cs.onSurfaceVariant),
                  ],
                ],
              ),
            ),
          ),
          if (_expanded && hasDetails)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final d in widget.details)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 5),
                            child: Container(
                              width: 4,
                              height: 4,
                              decoration: BoxDecoration(color: cs.onSurfaceVariant.withValues(alpha: 0.6), shape: BoxShape.circle),
                            ),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(d, style: TextStyle(fontSize: 12, height: 1.45, color: cs.onSurfaceVariant)),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
