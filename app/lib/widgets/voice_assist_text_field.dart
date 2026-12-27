import 'dart:async';

import 'package:flutter/material.dart';

import '../services/voice_input_service.dart';
import 'ai/voice_input_button.dart';

/// F2：快速录入用的「输入框 + 语音」组件。
///
/// - 识别文字只追加到 [controller]，保留听写前原有文字与可编辑状态；**绝不提交**，
///   宿主仍然只通过自己的「存入 / 保存」按钮落库；
/// - 听写中显示「取消语音」：取消本次听写、丢弃后续识别结果并恢复听写前原文；
/// - 听写结束且本次识别改写过文本时显示「撤销语音」：同样恢复到听写前原文；
/// - 麦克风权限被拒 / 引擎不可用 / 平台不支持 / 中途失败：沿用 [VoiceInputButton]
///   的原有 SnackBar 提示，[controller] 始终可继续键盘输入；
/// - 传入 [voiceService] 时复用外部服务（组件不释放它，仅在听写中卸载时取消）；
///   不传时组件自建服务并负责释放。
class VoiceAssistTextField extends StatefulWidget {
  const VoiceAssistTextField({
    super.key,
    required this.controller,
    this.voiceService,
    this.fieldKey,
    this.voiceButtonKey,
    this.undoButtonKey,
    this.statusKey,
    this.labelText,
    this.hintText,
    this.autofocus = false,
    this.minLines,
    this.maxLines,
    this.enabled = true,
    this.onChanged,
    this.onSubmitted,
  });

  /// 真实编辑框控制器：识别文字会追加到这里，用户始终可以直接修改。
  final TextEditingController controller;

  /// 可选的共享语音服务；为空时自建。
  final VoiceInputService? voiceService;

  final Key? fieldKey;
  final Key? voiceButtonKey;
  final Key? undoButtonKey;
  final Key? statusKey;
  final String? labelText;
  final String? hintText;
  final bool autofocus;
  final int? minLines;
  final int? maxLines;
  final bool enabled;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<VoiceAssistTextField> createState() => _VoiceAssistTextFieldState();
}

class _VoiceAssistTextFieldState extends State<VoiceAssistTextField> {
  late VoiceInputService _service;
  bool _ownsService = false;

  /// 交给 [VoiceInputButton] 的草稿控制器：按钮只写这里，由本组件决定如何合并到
  /// 真实编辑框，这样可以在「取消/撤销」时完整恢复听写前原文。
  final TextEditingController _voiceCtrl = TextEditingController();

  String? _pendingPrefix;
  DateTime? _pendingAt;
  String? _preVoiceText;
  bool _sessionStarted = false;
  bool _sessionEnded = false;
  bool _listening = false;
  bool _voiceChanged = false;

  @override
  void initState() {
    super.initState();
    _adopt(widget.voiceService);
  }

  void _adopt(VoiceInputService? service) {
    _service = service ?? VoiceInputService();
    _ownsService = service == null;
  }

  @override
  void didUpdateWidget(covariant VoiceAssistTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.voiceService != widget.voiceService) {
      final old = _service;
      if (_ownsService) {
        unawaited(old.dispose());
      } else {
        unawaited(old.cancel());
      }
      _adopt(widget.voiceService);
      _resetSession(clearSnapshot: true);
      _voiceCtrl.clear();
    }
  }

  @override
  void dispose() {
    final service = _service;
    if (_ownsService) {
      unawaited(service.dispose());
    } else if (_listening || service.isListening) {
      unawaited(service.cancel());
    }
    _voiceCtrl.dispose();
    super.dispose();
  }

  void _resetSession({required bool clearSnapshot}) {
    _listening = false;
    _sessionStarted = false;
    _sessionEnded = false;
    _voiceChanged = false;
    _pendingPrefix = null;
    _pendingAt = null;
    if (clearSnapshot) _preVoiceText = null;
  }

  /// 在按钮处理点按前抓住当前真实文本。权限拒绝等「没有真正开始」的情况不会
  /// 触发 onListeningChanged，因此这里只暂存为 pending，不改已有撤销快照。
  void _onPointerDown(PointerDownEvent event) {
    if (_listening || _service.isListening) return;
    _pendingPrefix = widget.controller.text;
    _pendingAt = DateTime.now();
    _sessionStarted = false;
    _sessionEnded = false;
    _voiceCtrl.clear();
  }

  /// 在第一次写入识别文字前记录“本次听写前原文”，作为取消/撤销的恢复目标。
  void _commitSession() {
    if (_sessionStarted) return;
    _sessionStarted = true;
    final pending = _pendingPrefix;
    final at = _pendingAt;
    final fresh =
        pending != null &&
        at != null &&
        DateTime.now().difference(at) < const Duration(seconds: 3);
    _preVoiceText = fresh ? pending : widget.controller.text;
    _pendingPrefix = null;
    _pendingAt = null;
    _voiceChanged = false;
  }

  void _applyVoiceText(String text) {
    if (!mounted) return;
    _commitSession();
    final prefix = _preVoiceText ?? '';
    final next = '$prefix$text';
    if (widget.controller.text != next) {
      widget.controller.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    }
    if (next != prefix) _voiceChanged = true;
    setState(() {});
  }

  void _handlePartial(String text) => _applyVoiceText(text);

  void _handleFinal(String text) => _applyVoiceText(text);

  void _handleListeningChanged(bool listening) {
    if (!mounted) return;
    if (listening) {
      // 支持键盘/无障碍直接激活按钮（无 onPointerDown）：上一次会话已结束时，
      // 重新开始，用真实编辑框当前文本作为本次原文。
      if (_sessionEnded) {
        _sessionStarted = false;
        _sessionEnded = false;
      }
      _commitSession();
      setState(() => _listening = true);
      return;
    }
    setState(() {
      _listening = false;
      // 停止后引擎仍可能补发 final：保留本次快照，不在此处重置 _sessionStarted。
      // 即使此刻还没有 partial（_voiceChanged=false），也不能清掉听写前原文，
      // 否则随后到达的 final 会丢掉用户原有的输入。
      _sessionEnded = true;
    });
  }

  Future<void> _undoVoice() async {
    final restore = _preVoiceText;
    if (restore == null) return;
    if (_listening || _service.isListening) {
      await _service.cancel();
    }
    if (!mounted) return;
    _voiceCtrl.clear();
    widget.controller.value = TextEditingValue(
      text: restore,
      selection: TextSelection.collapsed(offset: restore.length),
    );
    setState(() => _resetSession(clearSnapshot: true));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final showVoiceAction = _listening || _voiceChanged;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                key: widget.fieldKey,
                controller: widget.controller,
                autofocus: widget.autofocus,
                minLines: widget.minLines,
                maxLines: widget.maxLines,
                enabled: widget.enabled,
                onChanged: widget.onChanged,
                onSubmitted: widget.onSubmitted,
                decoration: InputDecoration(
                  labelText: widget.labelText,
                  hintText: widget.hintText,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Listener(
              onPointerDown: _onPointerDown,
              child: VoiceInputButton(
                key: widget.voiceButtonKey,
                service: _service,
                controller: _voiceCtrl,
                enabled: widget.enabled,
                onPartial: _handlePartial,
                onFinal: _handleFinal,
                onListeningChanged: _handleListeningChanged,
              ),
            ),
          ],
        ),
        if (showVoiceAction)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  _listening
                      ? '正在听写，识别文字只会填入输入框，不会自动提交'
                      : '已填入识别文字，可直接修改；确认后再点「存入」',
                  key: widget.statusKey,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                TextButton.icon(
                  key: widget.undoButtonKey,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => unawaited(_undoVoice()),
                  icon: Icon(
                    _listening ? Icons.close_rounded : Icons.undo_rounded,
                    size: 16,
                  ),
                  label: Text(_listening ? '取消语音' : '撤销语音'),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
