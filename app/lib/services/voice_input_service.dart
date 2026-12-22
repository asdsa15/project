import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

/// v1.8 §3.1A 语音输入状态码。
///
/// 对外只用这一组状态表达结果：任何权限拒绝、引擎缺失、平台不支持或插件异常
/// 都会被 [VoiceInputService] 捕获并映射为明确状态，不向界面抛未捕获异常。
enum VoiceInputStatus {
  /// 已就绪（未在听写）。
  ready,

  /// 正在听写中。
  listening,

  /// 用户拒绝了麦克风 / 语音识别权限（或系统不再允许弹窗）。
  permissionDenied,

  /// 当前设备没有可用的语音识别引擎（或识别服务暂时不可达）。
  unavailable,

  /// 当前平台 / 宿主未注册 speech_to_text 插件。
  unsupported,

  /// 已有一次听写进行中。
  busy,

  /// 其它平台异常。
  error,

  /// 服务已释放。
  disposed,
}

extension VoiceInputStatusX on VoiceInputStatus {
  bool get isListening => this == VoiceInputStatus.listening;

  bool get isFailure =>
      this == VoiceInputStatus.permissionDenied ||
      this == VoiceInputStatus.unavailable ||
      this == VoiceInputStatus.unsupported ||
      this == VoiceInputStatus.error ||
      this == VoiceInputStatus.disposed;

  /// 面向用户的降级提示（界面 SnackBar 直接展示；输入框始终可继续打字）。
  String get userMessage {
    switch (this) {
      case VoiceInputStatus.ready:
        return '语音输入已就绪';
      case VoiceInputStatus.listening:
        return '正在聆听，请说话…';
      case VoiceInputStatus.permissionDenied:
        return '没有麦克风或语音识别权限，请在系统设置中允许后重试，也可以直接打字输入';
      case VoiceInputStatus.unavailable:
        return '当前设备没有可用的语音识别引擎，请直接打字输入';
      case VoiceInputStatus.unsupported:
        return '当前平台暂不支持语音输入，请直接打字输入';
      case VoiceInputStatus.busy:
        return '正在听写中，请稍候';
      case VoiceInputStatus.error:
        return '语音输入出了点问题，请重试或直接打字输入';
      case VoiceInputStatus.disposed:
        return '语音输入已关闭，请重新打开输入框后再试';
    }
  }
}

/// 语音服务 / 适配器抛出的带状态码异常（服务内部会转为 [VoiceInputStatus]）。
class VoiceInputException implements Exception {
  VoiceInputException(this.status, [this.detail]);

  final VoiceInputStatus status;
  final String? detail;

  @override
  String toString() => 'VoiceInputException(${status.name}${detail == null ? '' : ': $detail'})';
}

typedef SpeechEngineErrorCallback = void Function(String errorMsg, bool permanent);
typedef SpeechEngineStatusCallback = void Function(String status);
typedef SpeechEngineResultCallback = void Function(String text, bool isFinal);

/// 对 `speech_to_text` 的最小抽象：生产环境用 [SpeechToTextEngine]，
/// 测试注入 fake 即可驱动 partial / final / 权限拒绝 / 引擎不可用等分支。
abstract class SpeechEngine {
  /// 当前平台是否被插件支持（Android / iOS / macOS / Windows / Web）。
  bool get isSupported;

  /// 初始化后引擎是否可用。
  bool get isAvailable;

  bool get isListening;

  /// 返回是否初始化成功；失败时可能先回调 [onError]（如 `error_permission`）。
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  });

  /// 是否已获得麦克风 / 语音识别权限。
  Future<bool> hasPermission();

  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor,
    Duration pauseFor,
  });

  Future<void> stop();

  Future<void> cancel();
}

/// `speech_to_text` 适配器（7.x API）。仅做实时听写，不录音、不上传音频文件。
class SpeechToTextEngine implements SpeechEngine {
  SpeechToTextEngine({stt.SpeechToText? speech}) : _speech = speech ?? stt.SpeechToText();

  final stt.SpeechToText _speech;

  @override
  bool get isSupported {
    if (kIsWeb) return true;
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
      case TargetPlatform.iOS:
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
        return true;
      case TargetPlatform.linux:
      case TargetPlatform.fuchsia:
        return false;
    }
  }

  @override
  bool get isAvailable => _speech.isAvailable;

  @override
  bool get isListening => _speech.isListening;

  @override
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  }) {
    return _speech.initialize(
      onError: (e) => onError(e.errorMsg, e.permanent),
      onStatus: onStatus,
      finalTimeout: const Duration(seconds: 2),
    );
  }

  @override
  Future<bool> hasPermission() => _speech.hasPermission;

  @override
  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) async {
    await _speech.listen(
      onResult: (r) => onResult(r.recognizedWords, r.finalResult),
      listenOptions: stt.SpeechListenOptions(
        cancelOnError: false,
        partialResults: true,
        listenMode: stt.ListenMode.dictation,
        autoPunctuation: true,
        listenFor: listenFor,
        pauseFor: pauseFor,
        localeId: localeId,
      ),
    );
  }

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() => _speech.cancel();
}

typedef VoiceTextCallback = void Function(String text);
typedef VoiceStatusCallback = void Function(VoiceInputStatus status);

/// 把 speech_to_text 的错误码映射为界面可处理的状态码。
VoiceInputStatus voiceInputStatusFromSpeechError(String errorMsg) {
  final code = errorMsg.toLowerCase();
  if (code.contains('permission') || code.contains('not_allowed') || code.contains('denied')) {
    return VoiceInputStatus.permissionDenied;
  }
  if (code.contains('unsupported') || code.contains('not_supported')) {
    return VoiceInputStatus.unsupported;
  }
  if (code.contains('unavailable') ||
      code.contains('not_available') ||
      code.contains('no_engine') ||
      code.contains('no engine') ||
      code.contains('language') ||
      code.contains('network') ||
      code.contains('server') ||
      code.contains('service')) {
    return VoiceInputStatus.unavailable;
  }
  return VoiceInputStatus.error;
}

/// v1.8 §3.1A：语音输入服务（封装 [SpeechEngine]，默认 `speech_to_text`）。
///
/// 生命周期：`initialize()` → `start(onPartial:, onFinal:)` →（用户再次点按）`stop()`
/// 或 `cancel()` → `dispose()`。任何公开方法都不会抛异常；结果用 [VoiceInputStatus] 表达。
class VoiceInputService {
  VoiceInputService({SpeechEngine? engine, bool? platformSupported})
      : _engine = engine ?? SpeechToTextEngine(),
        _platformSupportedOverride = platformSupported;

  final SpeechEngine _engine;
  final bool? _platformSupportedOverride;

  bool _disposed = false;
  bool _listening = false;
  bool _initializedOk = false;
  VoiceInputStatus _status = VoiceInputStatus.ready;
  int _session = 0;
  Completer<VoiceInputStatus>? _initCompleter;
  VoiceTextCallback? _onPartial;
  VoiceTextCallback? _onFinal;
  VoiceStatusCallback? _onStateChange;
  String _lastPartial = '';
  VoiceInputStatus? _lastInitErrorStatus;

  /// 最近一次状态码。
  VoiceInputStatus get status => _status;

  /// 当前是否在听写（用户已点停止但 final 尚未到达时仍为 true）。
  bool get isListening => _listening && !_disposed;

  bool get _platformSupported => _platformSupportedOverride ?? _engine.isSupported;

  /// 是否可用：平台受支持、已成功初始化且引擎报告可用。
  bool get isAvailable =>
      !_disposed && _platformSupported && _initializedOk && _engine.isAvailable;

  /// 初始化语音引擎。返回 [VoiceInputStatus.ready] 表示可用；
  /// 权限拒绝 / 引擎不可用 / 平台不支持 / 异常分别返回对应状态码。
  Future<VoiceInputStatus> initialize() {
    if (_disposed) return Future.value(VoiceInputStatus.disposed);
    final pending = _initCompleter;
    if (pending != null) return pending.future;
    final completer = Completer<VoiceInputStatus>();
    _initCompleter = completer;
    _runInitialize().then((status) {
      _initCompleter = null;
      if (!completer.isCompleted) completer.complete(status);
    });
    return completer.future;
  }

  Future<VoiceInputStatus> _runInitialize() async {
    _lastInitErrorStatus = null;
    if (!_platformSupported) {
      _status = VoiceInputStatus.unsupported;
      return _status;
    }
    if (_initializedOk && _engine.isAvailable) {
      _status = VoiceInputStatus.ready;
      return _status;
    }
    bool ok = false;
    try {
      ok = await _engine.initialize(
        onError: (msg, permanent) {
          _lastInitErrorStatus = voiceInputStatusFromSpeechError(msg);
          if (_initializedOk) _handleEngineError(msg, permanent);
        },
        onStatus: _handleEngineStatus,
      );
    } catch (e) {
      _initializedOk = false;
      _status = _mapException(e);
      return _status;
    }
    if (_disposed) {
      _status = VoiceInputStatus.disposed;
      return _status;
    }
    if (!ok) {
      _initializedOk = false;
      final initError = _lastInitErrorStatus;
      if (initError == VoiceInputStatus.permissionDenied) {
        _status = VoiceInputStatus.permissionDenied;
        return _status;
      }
      bool permitted = false;
      try {
        permitted = await _engine.hasPermission();
      } catch (_) {
        permitted = false;
      }
      if (!permitted) {
        _status = VoiceInputStatus.permissionDenied;
      } else if (initError == VoiceInputStatus.unsupported) {
        _status = VoiceInputStatus.unsupported;
      } else {
        _status = VoiceInputStatus.unavailable;
      }
      return _status;
    }
    _initializedOk = true;
    _status = VoiceInputStatus.ready;
    return _status;
  }

  /// 开始一次听写：识别中的文字走 [onPartial]，最终结果走 [onFinal]。
  /// 返回 [VoiceInputStatus.listening] 表示已开始；其余状态码表示开始失败（已降级）。
  Future<VoiceInputStatus> start({
    required VoiceTextCallback onPartial,
    required VoiceTextCallback onFinal,
    VoiceStatusCallback? onStateChange,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) async {
    if (_disposed) return VoiceInputStatus.disposed;
    if (_listening) return VoiceInputStatus.busy;
    final init = await initialize();
    if (init != VoiceInputStatus.ready) return init;
    if (_disposed) return VoiceInputStatus.disposed;
    if (_listening) return VoiceInputStatus.busy;

    _onPartial = onPartial;
    _onFinal = onFinal;
    _onStateChange = onStateChange;
    _lastPartial = '';
    final session = ++_session;
    _listening = true;
    _status = VoiceInputStatus.listening;
    try {
      await _engine.listen(
        onResult: (text, isFinal) => _handleResult(text, isFinal, session),
        localeId: localeId,
        listenFor: listenFor,
        pauseFor: pauseFor,
      );
      if (_disposed || session != _session) return _status;
      // 引擎在 listen 期间已同步回报错误（如权限被撤销）时不再覆盖状态。
      if (!_listening || _status != VoiceInputStatus.listening) return _status;
      _emitState(VoiceInputStatus.listening);
      return VoiceInputStatus.listening;
    } catch (e) {
      if (_disposed || session != _session) return _status;
      _listening = false;
      _onPartial = null;
      _onFinal = null;
      _onStateChange = null;
      _status = _mapException(e);
      return _status;
    }
  }

  /// 请求结束听写并保留最后结果（引擎随后会通过 onFinal 回调最终文本）。
  Future<void> stop() async {
    if (_disposed || !_listening) return;
    try {
      await _engine.stop();
    } catch (e) {
      if (_disposed || !_listening) return;
      _listening = false;
      _status = _mapException(e);
      _emitState(_status);
    }
  }

  /// 取消听写：丢弃后续 partial / final 回调，状态回到 ready。
  Future<void> cancel() async {
    if (_disposed) return;
    _session++;
    final callback = _onStateChange;
    final wasActive = _listening || _status == VoiceInputStatus.listening;
    _listening = false;
    _status = VoiceInputStatus.ready;
    _onPartial = null;
    _onFinal = null;
    _onStateChange = null;
    _lastPartial = '';
    try {
      await _engine.cancel();
    } catch (_) {
      // 取消是尽力而为：即使平台报错也不向调用方抛出。
    }
    if (wasActive) _safeNotify(callback, VoiceInputStatus.ready);
  }

  /// 释放资源；可重复调用，不抛异常。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _session++;
    _listening = false;
    _status = VoiceInputStatus.disposed;
    _onPartial = null;
    _onFinal = null;
    _onStateChange = null;
    _lastPartial = '';
    try {
      await _engine.cancel();
    } catch (_) {
      // 释放阶段忽略平台异常。
    }
  }

  void _handleResult(String text, bool isFinal, int session) {
    if (_disposed || session != _session) return;
    final cleaned = text.trim();
    if (isFinal) {
      _listening = false;
      final callback = _onStateChange;
      final resultCallback = _onFinal;
      final fallback = _lastPartial;
      _status = VoiceInputStatus.ready;
      _lastPartial = '';
      final finalText = cleaned.isNotEmpty ? cleaned : fallback;
      if (finalText.isNotEmpty) resultCallback?.call(finalText);
      _safeNotify(callback, VoiceInputStatus.ready);
    } else if (cleaned.isNotEmpty) {
      _lastPartial = cleaned;
      _onPartial?.call(cleaned);
    }
  }

  void _handleEngineError(String errorMsg, bool permanent) {
    if (_disposed) return;
    final code = errorMsg.toLowerCase();
    // 没识别到内容 / 静默超时只是本次听写自然结束，不算错误。
    if (code == 'error_no_match' || code == 'error_speech_timeout') {
      if (_listening) {
        _listening = false;
        _status = VoiceInputStatus.ready;
        final callback = _onStateChange;
        _safeNotify(callback, VoiceInputStatus.ready);
      }
      return;
    }
    _listening = false;
    _status = voiceInputStatusFromSpeechError(errorMsg);
    final callback = _onStateChange;
    _safeNotify(callback, _status);
  }

  void _handleEngineStatus(String status) {
    if (_disposed) return;
    if (status == 'done' || status == 'notListening') {
      if (_listening) {
        _listening = false;
        _status = VoiceInputStatus.ready;
        final callback = _onStateChange;
        _safeNotify(callback, VoiceInputStatus.ready);
      }
    }
  }

  void _emitState(VoiceInputStatus status) {
    _safeNotify(_onStateChange, status);
  }

  void _safeNotify(VoiceStatusCallback? callback, VoiceInputStatus status) {
    if (callback == null || _disposed) return;
    try {
      callback(status);
    } catch (_) {
      // 界面回调异常不应打断语音服务状态机。
    }
  }

  VoiceInputStatus _mapException(Object e) {
    if (e is VoiceInputException) return e.status;
    if (e is MissingPluginException || e is UnimplementedError) {
      return VoiceInputStatus.unsupported;
    }
    if (e is PlatformException) {
      final code = '${e.code} ${e.message ?? ''}'.toLowerCase();
      if (code.contains('permission') || code.contains('denied')) {
        return VoiceInputStatus.permissionDenied;
      }
      if (code.contains('unsupport') || code.contains('not implemented') || code.contains('not_implemented')) {
        return VoiceInputStatus.unsupported;
      }
      if (code.contains('unavailable') || code.contains('not_available') || code.contains('no_engine')) {
        return VoiceInputStatus.unavailable;
      }
      return VoiceInputStatus.error;
    }
    final text = e.toString().toLowerCase();
    if (text.contains('permission')) return VoiceInputStatus.permissionDenied;
    if (text.contains('missingplugin') || text.contains('unsupported')) {
      return VoiceInputStatus.unsupported;
    }
    if (text.contains('unavailable')) return VoiceInputStatus.unavailable;
    return VoiceInputStatus.error;
  }
}
