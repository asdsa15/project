import 'package:flutter/material.dart';

/// 空会话保留的少量可编辑示例：点击只填入输入框并聚焦，可改完再点发送。
class ChatEmptyPrompt {
  final String text;
  final IconData icon;

  const ChatEmptyPrompt(this.text, this.icon);
}

const List<ChatEmptyPrompt> kChatEmptyPrompts = [
  ChatEmptyPrompt('帮我记一笔：午饭 25 元，餐饮', Icons.edit_note_rounded),
  ChatEmptyPrompt('这个月餐饮花了多少？', Icons.pie_chart_outline_rounded),
  ChatEmptyPrompt('帮我排一下今天的待办', Icons.checklist_rounded),
  ChatEmptyPrompt('冰箱里现在有什么食材？', Icons.kitchen_outlined),
];

/// 「AI 规划」的示例（走 streamAiPlan 的 goal + scene 场景流，不是普通聊天）。
/// 同样只填入草稿并把规划场景挂在草稿上，点「发送」才真正请求。
class ChatPlanPrompt {
  final String keyName;
  final String label;
  final String goal;
  final String scene;

  const ChatPlanPrompt({
    required this.keyName,
    required this.label,
    required this.goal,
    required this.scene,
  });
}

const List<ChatPlanPrompt> kChatPlanPrompts = [
  ChatPlanPrompt(
    keyName: 'ai-plan-week',
    label: '这周怎么安排',
    goal: '根据我的待办、课表和预算，帮我规划这一周',
    scene: 'week',
  ),
  ChatPlanPrompt(
    keyName: 'ai-plan-budget',
    label: '这个月为什么超支',
    goal: '分析我这个月的支出，找出超支原因并给出调整建议',
    scene: 'budget',
  ),
  ChatPlanPrompt(
    keyName: 'ai-plan-meal',
    label: '今晚吃什么',
    goal: '根据冰箱库存和饮食偏好，推荐今晚吃什么',
    scene: 'meal',
  ),
];

/// 聊天空态：克制问候 + 少量可编辑示例 + AI 规划示例。
///
/// 所有示例都只产生草稿（回调由宿主填入输入框并聚焦），不会自动发送。
class ChatEmptyState extends StatelessWidget {
  /// 点击普通示例：宿主只填入草稿并聚焦。
  final ValueChanged<String> onSendPrompt;

  /// 点击 AI 规划示例：宿主只填入草稿并挂上规划场景。
  final void Function(String goal, String scene) onSendPlan;
  final bool enabled;

  const ChatEmptyState({
    super.key,
    required this.onSendPrompt,
    required this.onSendPlan,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          key: const ValueKey('ai-empty-state'),
          padding: const EdgeInsets.fromLTRB(16, 24, 16, 20),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: (constraints.maxHeight - 44).clamp(0, double.infinity),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: cs.primaryContainer,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.auto_awesome_rounded, color: cs.onPrimaryContainer, size: 23),
                        ),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '我是小账，今天想看点什么？',
                                style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700, fontSize: 20),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '记账、待办、预算和课表，都可以直接用一句话问我',
                                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Container(
                      key: const ValueKey('ai-empty-examples'),
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                '试试这些',
                                style: tt.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSurface,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '点一下填入输入框，可改完再发送',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (var i = 0; i < kChatEmptyPrompts.length; i++)
                                ActionChip(
                                  key: ValueKey('ai-empty-prompt-$i'),
                                  avatar: Icon(kChatEmptyPrompts[i].icon, size: 15, color: cs.primary),
                                  label: Text(
                                    kChatEmptyPrompts[i].text,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                  labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  backgroundColor: cs.surface,
                                  side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.55)),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  onPressed: enabled
                                      ? () => onSendPrompt(kChatEmptyPrompts[i].text)
                                      : null,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                      decoration: BoxDecoration(
                        color: cs.primaryContainer.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: cs.primary.withValues(alpha: 0.14)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.auto_awesome_outlined, size: 16, color: cs.primary),
                              const SizedBox(width: 6),
                              Text(
                                'AI 规划',
                                style: tt.labelLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSurface,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  '结合你的待办、预算和库存给出方案',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final plan in kChatPlanPrompts)
                                ActionChip(
                                  key: ValueKey(plan.keyName),
                                  avatar: Icon(Icons.auto_awesome_outlined, size: 15, color: cs.primary),
                                  label: Text(plan.label, style: const TextStyle(fontSize: 13)),
                                  labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  backgroundColor: cs.surface,
                                  side: BorderSide(color: cs.primary.withValues(alpha: 0.25)),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  onPressed: enabled ? () => onSendPlan(plan.goal, plan.scene) : null,
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
