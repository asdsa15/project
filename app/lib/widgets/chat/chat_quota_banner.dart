import 'package:flutter/material.dart';

import '../../utils/chat_format.dart';

/// 顶部额度提示条：仅在额度使用超过 80% 时出现，平时不占空间。
class ChatQuotaBanner extends StatelessWidget {
  final int windowHours;
  final int used;
  final int limit;

  const ChatQuotaBanner({
    super.key,
    required this.windowHours,
    required this.used,
    required this.limit,
  });

  @override
  Widget build(BuildContext context) {
    if (!aiQuotaShouldWarn(used, limit)) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final ratio = aiQuotaRatio(used, limit).clamp(0.0, 1.0).toDouble();
    final almostOut = ratio >= 0.95;
    return Container(
      key: const ValueKey('ai-quota-warning'),
      padding: const EdgeInsets.fromLTRB(14, 7, 14, 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
        border: Border(bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.bolt_rounded, size: 15, color: almostOut ? cs.error : cs.primary),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  aiQuotaWarningText(used, limit, windowHours),
                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: cs.onSurface),
                ),
              ),
              Text(
                '${aiFormatTokens(used)} / ${aiFormatTokens(limit)} tokens',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: ratio,
              minHeight: 2.5,
              backgroundColor: cs.surfaceContainerHighest,
              color: almostOut ? cs.error : cs.primary,
            ),
          ),
        ],
      ),
    );
  }
}
