import 'package:flutter/material.dart';

/// 场景模板：只生成可编辑草稿（由宿主填入输入框并聚焦），绝不直接发送。
class ChatSceneChip {
  final String label;
  final IconData icon;
  final String prompt;

  const ChatSceneChip(this.label, this.icon, this.prompt);
}

/// 四个高频场景；展示于 `＋` 面板的「场景」分组（不再常驻在输入区上方）。
const List<ChatSceneChip> kChatSceneChips = [
  ChatSceneChip('记一笔', Icons.edit_note_rounded, '帮我记一笔：'),
  ChatSceneChip('查本月支出', Icons.pie_chart_outline_rounded, '这个月一共花了多少钱？'),
  ChatSceneChip('排待办', Icons.checklist_rounded, '帮我排一下今天的待办'),
  ChatSceneChip('查冰箱', Icons.kitchen_outlined, '冰箱里现在有什么食材？'),
];

/// 常态一行输入工具：`＋ 输入消息… 语音 发送`；发送中原位变为停止。
///
/// - 仅当有待发送附件（或正在解析/上传）时，才在输入行上方显示预览条；
/// - 附件、场景与全局搜索统一收进宿主 `onAttach`（＋ 面板）；
/// - [showSceneChips] / [onScenePrompt] 仅为兼容旧调用保留，不再渲染常驻场景条。
class ChatComposer extends StatelessWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool sending;

  /// 附件任务忙碌（图片上传或文档解析中）：`＋` 暂时禁用并显示进度圈。
  final bool uploadingImage;
  final bool hasPendingImages;
  final bool canSend;

  /// 旧参数：常态场景条已移除，保留仅为兼容既有测试/调用方。
  final bool showSceneChips;

  /// 仅在有附件/解析中时非空，显示在输入行上方。
  final Widget? pendingImagesStrip;

  /// v1.8 可选语音按钮插槽：非空时替换默认的麦克风 IconButton（默认仍走 [onVoice]，
  /// 旧行为与测试不变）。宿主可传 `VoiceInputButton(controller: ..., ...)`。
  final Widget? voiceButton;
  final VoidCallback onAttach;
  final VoidCallback onVoice;
  final VoidCallback onSend;
  final VoidCallback onStop;

  /// 旧参数：宿主现在只把模板填入草稿，绝不在此回调中发送。
  final ValueChanged<String> onScenePrompt;

  const ChatComposer({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.sending,
    required this.uploadingImage,
    required this.hasPendingImages,
    required this.canSend,
    required this.showSceneChips,
    required this.onAttach,
    required this.onVoice,
    required this.onSend,
    required this.onStop,
    required this.onScenePrompt,
    this.pendingImagesStrip,
    this.voiceButton,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final attachBusy = sending || uploadingImage;
    final sendColor = cs.primary;
    final sendIconColor = cs.onPrimary;

    return Material(
      color: cs.surface,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 只有附件/解析中才出现预览条；没有附件时输入区严格保持一行。
            if (pendingImagesStrip != null) pendingImagesStrip!,
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 4, 8, 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  IconButton(
                    key: const ValueKey('ai-chat-attach'),
                    tooltip: uploadingImage ? '附件处理中…' : '添加附件、场景与搜索',
                    onPressed: attachBusy ? null : onAttach,
                    icon: uploadingImage
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.add_circle_outline_rounded, size: 24),
                    color: cs.onSurfaceVariant,
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 40, height: 44),
                    padding: EdgeInsets.zero,
                  ),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('ai-chat-input'),
                      controller: controller,
                      focusNode: focusNode,
                      minLines: 1,
                      maxLines: 5,
                      keyboardType: TextInputType.multiline,
                      textInputAction: TextInputAction.newline,
                      style: const TextStyle(fontSize: 14.5, height: 1.35),
                      decoration: InputDecoration(
                        hintText: '输入消息…',
                        hintStyle: TextStyle(
                          color: cs.onSurfaceVariant.withValues(alpha: 0.8),
                          fontSize: 14.5,
                        ),
                        filled: true,
                        fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.55),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide.none,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.35)),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide(color: cs.primary.withValues(alpha: 0.55), width: 1.3),
                        ),
                        disabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.25)),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  voiceButton ??
                      IconButton(
                        key: const ValueKey('ai-chat-voice'),
                        tooltip: '语音输入（暂未开放）',
                        onPressed: onVoice,
                        icon: const Icon(Icons.mic_none_rounded, size: 23),
                        color: cs.onSurfaceVariant,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints.tightFor(width: 36, height: 44),
                        padding: EdgeInsets.zero,
                      ),
                  const SizedBox(width: 2),
                  // 发送与停止占同一个位置：发送中原位切换，窄屏也不挤掉。
                  if (sending)
                    IconButton.filled(
                      key: const ValueKey('ai-chat-stop'),
                      tooltip: '停止生成',
                      onPressed: uploadingImage ? null : onStop,
                      icon: const Icon(Icons.stop_rounded, size: 20),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        fixedSize: const Size(40, 40),
                        minimumSize: const Size(40, 40),
                        padding: EdgeInsets.zero,
                        backgroundColor: cs.primary,
                        foregroundColor: cs.onPrimary,
                      ),
                    )
                  else
                    IconButton.filled(
                      key: const ValueKey('ai-chat-send'),
                      tooltip: '发送',
                      onPressed: canSend ? onSend : null,
                      icon: Icon(
                        Icons.arrow_upward_rounded,
                        size: 20,
                        color: canSend
                            ? sendIconColor
                            : cs.onSurfaceVariant.withValues(alpha: 0.5),
                      ),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        fixedSize: const Size(40, 40),
                        minimumSize: const Size(40, 40),
                        padding: EdgeInsets.zero,
                        backgroundColor: canSend ? sendColor : cs.surfaceContainerHighest,
                        foregroundColor: sendIconColor,
                        disabledBackgroundColor: cs.surfaceContainerHighest,
                        disabledForegroundColor: cs.onSurfaceVariant.withValues(alpha: 0.5),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
