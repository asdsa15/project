import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/voice_input_service.dart';

/// v1.8 §3.1A：聊天输入框里的麦克风按钮。
///
/// - 空闲：麦克风图标；点按开始实时听写（仅 `speech_to_text` 实时转文字，不录音）。
/// - 听写中：图标高亮 + 脉动光圈（[ValueKey] `voice_input_pulse`）；再次点按结束并保留识别文本。
/// - 权限拒绝 / 引擎不可用 / 平台不支持：SnackBar 给出明确提示，按钮回到空闲，
///   输入框始终可用（不影响继续打字与发送）。
///
/// 识别文字写入 [controller]（保留开始听写前已有的文字，追加在末尾）；
/// 同时回调 [onPartial] / [onFinal]（可选）。可通过 [service] 注入共享实例，
/// 未注入时自行创建并在 dispose 时释放。
class VoiceInputButton extends StatefulWidget {
  const VoiceInputButton({
    Key? key,
    this.service,
    this.controller,
    this.onPartial,
    this.onFinal,
    this.onListeningChanged,
    this.localeId,
    this.enabled = true,
    this.iconSize = 23,
    this.listenFor = const Duration(seconds: 30),
    this.pauseFor = const Duration(seconds: 3),
  }) : super(key: key ?? const ValueKey('ai-chat-voice'));

  /// 可选的共享服务；为空时按钮自己创建并释放。
  final VoiceInputService? service;

  /// 识别出的文字实时写入该输入框控制器（partial 覆盖、final 定稿）。
  final TextEditingController? controller;

  final ValueChanged<String>? onPartial;
  final ValueChanged<String>? onFinal;

  /// 听写开始 / 结束（含降级结束）时回调，便于宿主更新界面。
  final ValueChanged<bool>? onListeningChanged;

  final String? localeId;
  final bool enabled;
  final double iconSize;
  final Duration listenFor;
  final Duration pauseFor;

  @override
  State<VoiceInputButton> createState() => _VoiceInputButtonState();
}

class _VoiceInputButtonState extends State<VoiceInputButton> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  VoiceInputService? _service;
  bool _ownsService = false;
  bool _listening = false;
  bool _starting = false;
  String _baseText = '';
  VoiceInputStatus? _asyncFailure;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 850));
    _adopt(widget.service);
  }

  void _adopt(VoiceInputService? service) {
    _service = service ?? VoiceInputService();
    _ownsService = service == null;
  }

  @override
  void didUpdateWidget(covariant VoiceInputButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.service != oldWidget.service) {
      final old = _service;
      if (old != null && _ownsService) {
        unawaited(old.dispose());
      } else if (old != null && _listening) {
        unawaited(old.cancel());
      }
      _listening = false;
      _starting = false;
      _pulse.stop();
      _pulse.value = 0;
      _adopt(widget.service);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    final service = _service;
    if (service != null) {
      if (_ownsService) {
        unawaited(service.dispose());
      } else if (_listening) {
        unawaited(service.cancel());
      }
    }
    super.dispose();
  }

  void _setListening(bool value) {
    if (_listening == value) return;
    if (!mounted) {
      _listening = value;
      return;
    }
    setState(() => _listening = value);
    if (value) {
      _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 0;
    }
    widget.onListeningChanged?.call(value);
  }

  Future<void> _onTap() async {
    final service = _service;
    if (service == null || _starting) return;
    if (_listening) {
      await _stop();
      return;
    }
    setState(() => _starting = true);
    _baseText = widget.controller?.text ?? '';
    _asyncFailure = null;
    final status = await service.start(
      onPartial: _handlePartial,
      onFinal: _handleFinal,
      onStateChange: _handleStateChange,
      localeId: widget.localeId,
      listenFor: widget.listenFor,
      pauseFor: widget.pauseFor,
    );
    if (!mounted) return;
    setState(() => _starting = false);
    if (status == VoiceInputStatus.listening) {
      _setListening(true);
    } else if (status != VoiceInputStatus.ready && status != VoiceInputStatus.busy) {
      // 若同一失败状态已经由 onStateChange 回调提示过，则不重复弹 SnackBar。
      if (_asyncFailure != status) _showError(status);
    }
    _asyncFailure = null;
  }

  Future<void> _stop() async {
    final service = _service;
    if (service == null) return;
    _setListening(false);
    await service.stop();
  }

  void _handleStateChange(VoiceInputStatus status) {
    if (!mounted) return;
    if (status == VoiceInputStatus.listening) {
      _setListening(true);
      return;
    }
    _setListening(false);
    if (status.isFailure) {
      _asyncFailure = status;
      _showError(status);
    }
  }

  void _handlePartial(String text) {
    _writeText(text);
    widget.onPartial?.call(text);
  }

  void _handleFinal(String text) {
    _writeText(text);
    widget.onFinal?.call(text);
  }

  void _writeText(String text) {
    final controller = widget.controller;
    if (controller == null) return;
    final next = '$_baseText$text';
    if (controller.text == next) return;
    controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  void _showError(VoiceInputStatus status) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(status.userMessage)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = _listening;
    final canTap = widget.enabled && !_starting;
    return Semantics(
      button: true,
      enabled: canTap,
      toggled: active,
      label: active ? '停止语音输入' : '语音输入',
      hint: active ? '正在聆听，再次点按结束并保留识别结果' : '点按开始实时听写，识别文字会填入输入框',
      child: SizedBox(
        width: 40,
        height: 44,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (active)
              AnimatedBuilder(
                animation: _pulse,
                builder: (context, child) {
                  final t = Curves.easeOut.transform(_pulse.value);
                  final size = 26 + 14 * t;
                  return Container(
                    key: const ValueKey('voice_input_pulse'),
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primary.withValues(alpha: 0.32 * (1 - t)),
                    ),
                  );
                },
              ),
            IconButton(
              key: const ValueKey('voice_input_button_icon'),
              tooltip: active ? '停止语音输入' : '语音输入',
              onPressed: canTap ? _onTap : null,
              icon: Icon(
                active ? Icons.mic_rounded : Icons.mic_none_rounded,
                size: widget.iconSize,
              ),
              color: active ? cs.primary : cs.onSurfaceVariant,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints.tightFor(width: 38, height: 44),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
      ),
    );
  }
}
