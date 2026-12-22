import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/voice_input_service.dart';
import 'package:lifeos_app/widgets/ai/proposal_edit_card.dart';
import 'package:lifeos_app/widgets/ai/voice_input_button.dart';
import 'package:lifeos_app/widgets/chat/chat_composer.dart';

/// v1.8 §3.1 A/B：语音输入（VoiceInputService / VoiceInputButton）、
/// 可编辑提案卡（ProposalEditCard）、ChatComposer 语音插槽的单元与组件测试。
/// 不依赖 ai_chat_page 已接线（接线见 docs/v18/patch-requests/ai-app.md）。

class _FakeSpeechEngine implements SpeechEngine {
  @override
  bool isSupported = true;

  @override
  bool isAvailable = false;

  @override
  bool isListening = false;

  bool initResult = true;
  bool permission = true;
  bool emitPermissionOnInit = false;
  Object? initError;
  Object? listenError;

  int initializeCalls = 0;
  int hasPermissionCalls = 0;
  int listenCalls = 0;
  int stopCalls = 0;
  int cancelCalls = 0;

  SpeechEngineResultCallback? resultCallback;
  SpeechEngineErrorCallback? errorCallback;
  SpeechEngineStatusCallback? statusCallback;
  String? lastLocaleId;
  Duration? lastListenFor;
  Duration? lastPauseFor;

  @override
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  }) async {
    initializeCalls++;
    errorCallback = onError;
    statusCallback = onStatus;
    if (initError != null) throw initError!;
    if (emitPermissionOnInit) onError('error_permission', true);
    if (initResult) isAvailable = true;
    return initResult;
  }

  @override
  Future<bool> hasPermission() async {
    hasPermissionCalls++;
    return permission;
  }

  @override
  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) async {
    listenCalls++;
    resultCallback = onResult;
    lastLocaleId = localeId;
    lastListenFor = listenFor;
    lastPauseFor = pauseFor;
    if (listenError != null) throw listenError!;
    isListening = true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    isListening = false;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    isListening = false;
  }

  void emitPartial(String text) => resultCallback?.call(text, false);
  void emitFinal(String text) => resultCallback?.call(text, true);
  void emitError(String code, {bool permanent = false}) => errorCallback?.call(code, permanent);
  void emitStatus(String status) => statusCallback?.call(status);
}

String _editableText(WidgetTester tester, String key) {
  final editable = tester.widget<EditableText>(
    find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(EditableText)),
  );
  return editable.controller.text;
}

Future<void> _pumpCard(WidgetTester tester, Widget child, {Size size = const Size(430, 1100)}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: child,
        ),
      ),
    ),
  );
  await tester.pump();
}

Map<String, dynamic> _txAction() => <String, dynamic>{
      'type': 'transaction',
      'amount': 12,
      'category': '餐饮',
      'occurred_at': '2026-12-20',
      'note': '午饭',
      'tx_type': 'expense',
      'source_message_id': 'msg-1',
    };

Future<void> _pumpVoiceHarness(
  WidgetTester tester,
  _FakeSpeechEngine engine,
  TextEditingController controller, {
  VoidCallback? onPressed,
  VoiceInputService? service,
}) async {
  final svc = service ?? VoiceInputService(engine: engine);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Column(
          children: [
            TextField(key: const ValueKey('plain-input'), controller: controller),
            VoiceInputButton(service: svc, controller: controller, onFinal: (_) => onPressed?.call()),
          ],
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  group('VoiceInputService（fake engine）', () {
    test('initialize → ready；start 后 partial/final 回调与状态流转正确', () async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      expect(service.isAvailable, isFalse, reason: '未初始化前不宣称可用');

      final init = await service.initialize();
      expect(init, VoiceInputStatus.ready);
      expect(service.isAvailable, isTrue);
      expect(service.status, VoiceInputStatus.ready);
      expect(engine.initializeCalls, 1);

      // 重复初始化复用同一结果，不重复调用引擎。
      expect(await service.initialize(), VoiceInputStatus.ready);
      expect(engine.initializeCalls, 1);

      final partials = <String>[];
      final finals = <String>[];
      final states = <VoiceInputStatus>[];
      final started = await service.start(
        onPartial: partials.add,
        onFinal: finals.add,
        onStateChange: states.add,
        localeId: 'zh_CN',
        listenFor: const Duration(seconds: 20),
        pauseFor: const Duration(seconds: 4),
      );
      expect(started, VoiceInputStatus.listening);
      expect(service.isListening, isTrue);
      expect(service.status, VoiceInputStatus.listening);
      expect(engine.listenCalls, 1);
      expect(engine.lastLocaleId, 'zh_CN');
      expect(engine.lastListenFor, const Duration(seconds: 20));
      expect(engine.lastPauseFor, const Duration(seconds: 4));
      expect(states, [VoiceInputStatus.listening]);

      engine.emitPartial('今天');
      engine.emitPartial('今天午饭');
      expect(partials, ['今天', '今天午饭']);
      expect(finals, isEmpty);
      expect(service.isListening, isTrue);

      engine.emitFinal('今天午饭花了30元');
      expect(finals, ['今天午饭花了30元']);
      expect(service.isListening, isFalse);
      expect(service.status, VoiceInputStatus.ready);
      expect(states.last, VoiceInputStatus.ready);

      // 引擎随后补发 done 不应重复通知。
      engine.emitStatus('done');
      expect(states.where((s) => s == VoiceInputStatus.ready).length, 1);
      expect(finals, ['今天午饭花了30元']);
    });

    test('final 为空时回退到最后一次 partial；纯空白 partial 被忽略', () async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final partials = <String>[];
      final finals = <String>[];
      await service.start(onPartial: partials.add, onFinal: finals.add);
      engine.emitPartial('   ');
      engine.emitPartial('记一笔');
      engine.emitFinal('   ');
      expect(partials, ['记一笔']);
      expect(finals, ['记一笔']);
      expect(service.isListening, isFalse);
    });

    test('权限拒绝（initialize 返回 false 且 hasPermission=false）→ permissionDenied，不进入听写、不抛异常', () async {
      final engine = _FakeSpeechEngine()
        ..initResult = false
        ..permission = false;
      final service = VoiceInputService(engine: engine);
      final init = await service.initialize();
      expect(init, VoiceInputStatus.permissionDenied);
      expect(service.status, VoiceInputStatus.permissionDenied);
      expect(service.isAvailable, isFalse);
      expect(engine.hasPermissionCalls, 1);

      final started = await service.start(onPartial: (_) {}, onFinal: (_) {});
      expect(started, VoiceInputStatus.permissionDenied);
      expect(engine.listenCalls, 0);
      expect(service.isListening, isFalse);
      expect(VoiceInputStatus.permissionDenied.userMessage, contains('权限'));
      expect(VoiceInputStatus.permissionDenied.isFailure, isTrue);
    });

    test('权限拒绝（initialize 以 error_permission 回调返回 false）→ permissionDenied', () async {
      final engine = _FakeSpeechEngine()
        ..initResult = false
        ..permission = true
        ..emitPermissionOnInit = true;
      final service = VoiceInputService(engine: engine);
      expect(await service.initialize(), VoiceInputStatus.permissionDenied);
      expect(await service.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.permissionDenied);
      expect(engine.listenCalls, 0);
    });

    test('引擎不可用（initialize false 但有权限）→ unavailable；isAvailable=false', () async {
      final engine = _FakeSpeechEngine()..initResult = false;
      final service = VoiceInputService(engine: engine);
      expect(await service.initialize(), VoiceInputStatus.unavailable);
      expect(service.status, VoiceInputStatus.unavailable);
      expect(service.isAvailable, isFalse);
      expect(await service.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.unavailable);
      expect(engine.listenCalls, 0);
      expect(VoiceInputStatus.unavailable.userMessage, contains('没有可用的语音识别引擎'));
    });

    test('平台不支持（Linux / 插件未注册）→ unsupported，且不调用引擎 initialize', () async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine, platformSupported: false);
      expect(await service.initialize(), VoiceInputStatus.unsupported);
      expect(service.status, VoiceInputStatus.unsupported);
      expect(service.isAvailable, isFalse);
      expect(engine.initializeCalls, 0);
      expect(await service.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.unsupported);
      expect(engine.listenCalls, 0);
      expect(VoiceInputStatus.unsupported.userMessage, contains('暂不支持语音输入'));
    });

    test('平台异常（PlatformException / MissingPluginException）被捕获为状态码，绝不外抛', () async {
      final platformEngine = _FakeSpeechEngine()
        ..initError = PlatformException(code: 'error', message: 'init exploded');
      final platformService = VoiceInputService(engine: platformEngine);
      expect(await platformService.initialize(), VoiceInputStatus.error);

      final deniedEngine = _FakeSpeechEngine()
        ..initError = PlatformException(code: 'permission_denied', message: 'no mic');
      expect(await VoiceInputService(engine: deniedEngine).initialize(), VoiceInputStatus.permissionDenied);

      final missingEngine = _FakeSpeechEngine()..initError = MissingPluginException('no impl');
      expect(await VoiceInputService(engine: missingEngine).initialize(), VoiceInputStatus.unsupported);

      final listenFailEngine = _FakeSpeechEngine()
        ..listenError = PlatformException(code: 'error', message: 'recognizer busy');
      final listenFailService = VoiceInputService(engine: listenFailEngine);
      expect(await listenFailService.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.error);
      expect(listenFailService.isListening, isFalse);
      expect(listenFailService.status, VoiceInputStatus.error);

      // 失败后仍可再次尝试（未卡死在 listening）。
      listenFailEngine.listenError = null;
      expect(await listenFailService.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.listening);
    });

    test('听写中权限被撤销 / 识别服务异常：通过 onStateChange 上报并复位', () async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final states = <VoiceInputStatus>[];
      final finals = <String>[];
      await service.start(onPartial: (_) {}, onFinal: finals.add, onStateChange: states.add);
      engine.emitError('error_permission', permanent: true);
      expect(states.last, VoiceInputStatus.permissionDenied);
      expect(service.isListening, isFalse);
      expect(finals, isEmpty);

      // 可重新开始；网络类错误映射为 unavailable。
      expect(await service.start(onPartial: (_) {}, onFinal: finals.add, onStateChange: states.add),
          VoiceInputStatus.listening);
      engine.emitError('error_network');
      expect(states.last, VoiceInputStatus.unavailable);
      expect(service.isListening, isFalse);

      // 可重新开始；error_no_match / error_speech_timeout 是自然结束，回到 ready。
      expect(await service.start(onPartial: (_) {}, onFinal: finals.add, onStateChange: states.add),
          VoiceInputStatus.listening);
      engine.emitError('error_no_match');
      expect(states.last, VoiceInputStatus.ready);
      expect(service.isListening, isFalse);
    });

    test('start 重入返回 busy；stop 转发引擎并保留 final；cancel 丢弃迟到结果；dispose 幂等', () async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final partials = <String>[];
      final finals = <String>[];
      await service.start(onPartial: partials.add, onFinal: finals.add);

      expect(await service.start(onPartial: partials.add, onFinal: finals.add), VoiceInputStatus.busy);
      expect(engine.listenCalls, 1);

      await service.stop();
      expect(engine.stopCalls, 1);
      engine.emitFinal('最终文本');
      expect(finals, ['最终文本']);
      expect(service.isListening, isFalse);

      // stop 后引擎已结束：再次 stop 不重复调用。
      await service.stop();
      expect(engine.stopCalls, 1);

      // cancel 丢弃之后迟到的 final。
      await service.start(onPartial: partials.add, onFinal: finals.add);
      final cancelsBefore = engine.cancelCalls;
      await service.cancel();
      expect(engine.cancelCalls, cancelsBefore + 1);
      expect(service.isListening, isFalse);
      expect(service.status, VoiceInputStatus.ready);
      engine.emitPartial('迟到 partial');
      engine.emitFinal('迟到 final');
      expect(partials, isEmpty);
      expect(finals, ['最终文本']);

      // stop 抛平台异常也要复位并上报错误状态。
      final failing = _StopThrowsEngine(_FakeSpeechEngine());
      final svc2 = VoiceInputService(engine: failing);
      final states2 = <VoiceInputStatus>[];
      await svc2.start(onPartial: (_) {}, onFinal: (_) {}, onStateChange: states2.add);
      await svc2.stop();
      expect(svc2.isListening, isFalse);
      expect(states2.last, VoiceInputStatus.error);

      await service.dispose();
      expect(service.status, VoiceInputStatus.disposed);
      final cancelsAfterDispose = engine.cancelCalls;
      await service.dispose();
      expect(engine.cancelCalls, cancelsAfterDispose, reason: '重复 dispose 不再调用引擎');
      expect(await service.start(onPartial: (_) {}, onFinal: (_) {}), VoiceInputStatus.disposed);
      expect(await service.initialize(), VoiceInputStatus.disposed);
    });
  });

  group('VoiceInputButton + ChatComposer', () {
    testWidgets('点按开始听写：录音脉动指示 + Semantics，partial/final 写入输入框并保留已有文字', (tester) async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController(text: '帮我记账');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                Expanded(child: TextField(key: const ValueKey('plain-input'), controller: controller)),
                VoiceInputButton(service: service, controller: controller),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      final semantics = tester.ensureSemantics();
      expect(
        tester.getSemantics(find.byKey(const ValueKey('ai-chat-voice'))).label,
        contains('语音输入'),
      );
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));

      expect(engine.listenCalls, 1);
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget, reason: '录音中显示脉动指示');
      expect(
        tester.getSemantics(find.byKey(const ValueKey('ai-chat-voice'))).label,
        contains('停止语音输入'),
      );
      // 脉动动画在推进（不要求精确尺寸，只验证有动画帧）。
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);

      engine.emitPartial('今天');
      await tester.pump();
      expect(controller.text, '帮我记账今天');

      engine.emitPartial('今天午饭花了30');
      await tester.pump();
      expect(controller.text, '帮我记账今天午饭花了30');
      expect(controller.selection.baseOffset, controller.text.length);

      // 再次点按：停止听写，脉动消失，等待 final。
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(engine.stopCalls, 1);
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);

      engine.emitFinal('今天午饭花了30元');
      await tester.pump();
      expect(controller.text, '帮我记账今天午饭花了30元');

      // 一次听写结束（稳定状态）后可再次点按开始。
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(engine.listenCalls, 2);
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('权限拒绝：弹 SnackBar 明确提示、不进入录音态，输入框仍可继续打字', (tester) async {
      final engine = _FakeSpeechEngine()
        ..initResult = false
        ..permission = false;
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pumpVoiceHarness(tester, engine, controller, service: service);

      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(SnackBar), findsOneWidget);
      expect(
        find.text('没有麦克风或语音识别权限，请在系统设置中允许后重试，也可以直接打字输入'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
      expect(engine.listenCalls, 0);

      // 降级后仍可继续打字；SnackBar 自动消失后按钮可再次尝试。
      await tester.enterText(find.byKey(const ValueKey('plain-input')), '直接打字也可以记账');
      expect(controller.text, '直接打字也可以记账');
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // 模拟用户去系统设置授予权限后重试。
      engine.initResult = true;
      engine.permission = true;
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(engine.listenCalls, 1);
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);
    });

    testWidgets('引擎不可用：SnackBar 提示改用键盘输入，不抛异常', (tester) async {
      final engine = _FakeSpeechEngine()..initResult = false;
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pumpVoiceHarness(tester, engine, controller, service: service);

      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('当前设备没有可用的语音识别引擎，请直接打字输入'), findsOneWidget);
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
      expect(engine.listenCalls, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('听写中权限被撤销：结束脉动并弹 SnackBar 降级提示', (tester) async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pumpVoiceHarness(tester, engine, controller, service: service);

      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);

      engine.emitError('error_permission', permanent: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining('没有麦克风或语音识别权限'), findsOneWidget);
    });

    testWidgets('VoiceInputButton 未注入 service 时自建并释放；外部 service 不在 dispose 时被销毁', (tester) async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await _pumpVoiceHarness(tester, engine, controller, service: service);
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(service.isListening, isTrue);

      // 卸载按钮：外部 service 仅被 cancel，不被 dispose。
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();
      expect(service.status, VoiceInputStatus.ready);
      expect(engine.cancelCalls, 1);

      // 自建 service 的按钮可独立工作并在卸载时不抛异常。
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: VoiceInputButton(controller: controller))));
      await tester.pump();
      expect(find.byKey(const ValueKey('ai-chat-voice')), findsOneWidget);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChatComposer 默认行为不回归：无 voiceButton 时仍走 onVoice 回调（旧测试语义）', (tester) async {
      final controller = TextEditingController();
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      var voiceTapped = 0;
      var sent = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatComposer(
              controller: controller,
              focusNode: focus,
              sending: false,
              uploadingImage: false,
              hasPendingImages: false,
              canSend: true,
              showSceneChips: false,
              onAttach: () {},
              onVoice: () => voiceTapped++,
              onSend: () => sent++,
              onStop: () {},
              onScenePrompt: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();

      final voice = find.byKey(const ValueKey('ai-chat-voice'));
      expect(voice, findsOneWidget);
      expect(tester.widget<IconButton>(voice).tooltip, '语音输入（暂未开放）');
      await tester.tap(voice);
      expect(voiceTapped, 1);

      await tester.enterText(find.byKey(const ValueKey('ai-chat-input')), '你好');
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      expect(sent, 1);
      expect(controller.text, '你好');
    });

    testWidgets('ChatComposer 带 VoiceInputButton 插槽：语音听写实时填入输入框，仍可打字与发送', (tester) async {
      final engine = _FakeSpeechEngine();
      final service = VoiceInputService(engine: engine);
      final controller = TextEditingController();
      final focus = FocusNode();
      addTearDown(controller.dispose);
      addTearDown(focus.dispose);
      final sentTexts = <String>[];
      var attachTapped = 0;
      var legacyVoiceTapped = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatComposer(
              controller: controller,
              focusNode: focus,
              sending: false,
              uploadingImage: false,
              hasPendingImages: false,
              canSend: true,
              showSceneChips: false,
              onAttach: () => attachTapped++,
              onVoice: () => legacyVoiceTapped++,
              onSend: () => sentTexts.add(controller.text),
              onStop: () {},
              onScenePrompt: (_) {},
              voiceButton: VoiceInputButton(service: service, controller: controller),
            ),
          ),
        ),
      );
      await tester.pump();

      // 插槽替换了默认按钮：只有一个 ai-chat-voice，且点击不会触发旧的 onVoice。
      expect(find.byKey(const ValueKey('ai-chat-voice')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);
      expect(legacyVoiceTapped, 0);
      expect(engine.listenCalls, 1);

      engine.emitPartial('今天午饭花了三十');
      await tester.pump();
      expect(controller.text, '今天午饭花了三十');
      // 再次点按麦克风结束听写，final 到达后定稿。
      await tester.tap(find.byKey(const ValueKey('ai-chat-voice')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(engine.stopCalls, 1);
      engine.emitFinal('今天午饭花了三十元');
      await tester.pump();
      expect(controller.text, '今天午饭花了三十元');

      // 发送语音识别出的内容。
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      expect(sentTexts, ['今天午饭花了三十元']);

      // 发完后继续键盘输入并发送，行为与旧版一致。
      await tester.enterText(find.byKey(const ValueKey('ai-chat-input')), '再加一杯咖啡');
      await tester.tap(find.byKey(const ValueKey('ai-chat-send')));
      await tester.pump();
      expect(sentTexts, ['今天午饭花了三十元', '再加一杯咖啡']);

      await tester.tap(find.byKey(const ValueKey('ai-chat-attach')));
      expect(attachTapped, 1);
    });
  });

  group('ProposalEditCard', () {
    test('金额/分类/备注校验函数（纯函数）', () {
      expect(validateProposalAmountInput('12'), isNull);
      expect(validateProposalAmountInput(' 12.5 '), isNull);
      expect(validateProposalAmountInput('12.50'), isNull);
      expect(validateProposalAmountInput('0'), '金额必须大于 0');
      expect(validateProposalAmountInput('0.00'), '金额必须大于 0');
      expect(validateProposalAmountInput('-3'), '金额必须大于 0');
      expect(validateProposalAmountInput('12.345'), '金额最多保留两位小数');
      expect(validateProposalAmountInput('abc'), '请输入有效金额（数字，最多两位小数）');
      expect(validateProposalAmountInput(''), '请填写金额');
      expect(validateProposalAmountInput('999999999999'), '金额超出可保存范围');
      expect(normalizeProposalAmount('12'), '12.00');
      expect(normalizeProposalAmount(' 12.5 '), '12.50');
      expect(normalizeProposalAmount('0.1'), '0.10');

      expect(validateProposalDateInput('2026-12-20'), isNull);
      expect(validateProposalDateInput('2024-02-29'), isNull);
      expect(validateProposalDateInput('2026-02-30'), '日期无效');
      expect(validateProposalDateInput('2026-2-3'), '日期格式应为 YYYY-MM-DD');
      expect(validateProposalDateInput(''), '请填写日期（YYYY-MM-DD）');
      expect(validateProposalDateInput('', required: false), isNull);
    });

    testWidgets('改金额/分类/备注后提交：payload 与界面显示一致（金额规范化为两位小数）', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      Completer<void>? gate;
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          proposalId: 'p1',
          onSubmit: (edited) {
            payloads.add(edited);
            gate = Completer<void>();
            return gate!.future;
          },
        ),
      );

      expect(find.byKey(const ValueKey('proposal_edit_amount')), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_category')), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsOneWidget);
      expect(_editableText(tester, 'proposal_edit_amount'), '12.00');
      expect(_editableText(tester, 'proposal_edit_category'), '餐饮');

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_amount')), ' 88.5 ');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_category')), ' 交通 ');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_note')), ' 打车回家 ');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();

      expect(payloads, hasLength(1));
      final payload = payloads.single;
      expect(payload['type'], 'transaction');
      expect(payload['tx_type'], 'expense');
      expect(payload['source_message_id'], 'msg-1');
      expect(payload['occurred_at'], '2026-12-20');
      expect(payload['amount'], isA<double>());
      expect(payload['amount'], 88.5);
      expect(payload['category'], '交通');
      expect(payload['note'], '打车回家');
      expect(payload.containsKey('proposal_id'), isFalse);

      // 提交中（字段仍可见）界面显示 == 提交 payload（金额 '88.50' ↔ 88.5、分类/备注去空白）。
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsOneWidget);
      expect(_editableText(tester, 'proposal_edit_amount'), '88.50');
      expect(_editableText(tester, 'proposal_edit_category'), '交通');
      expect(_editableText(tester, 'proposal_edit_note'), '打车回家');

      gate!.complete();
      await tester.pump();
      await tester.pump();

      // 成功态：回执与摘要来自实际提交的 payload。
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
      final receipt = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_receipt'))).data!;
      expect(receipt, '已提交 · 回执已生成');
      final summary = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
      expect(summary, contains('支出'));
      expect(summary, contains('¥88.50'));
      expect(summary, contains('交通'));
      expect(summary, contains('2026-12-20'));
      expect(summary, contains('打车回家'));
      expect(find.text('已提交'), findsOneWidget);
    });

    testWidgets('非法金额（0 / 负数 / 三位小数 / 非数字 / 空）被校验拦截，不调用 onSubmit、不篡改输入', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          proposalId: 'p1',
          onSubmit: (edited) async => payloads.add(edited),
        ),
      );

      Future<void> expectRejected(String input, String error) async {
        await tester.enterText(find.byKey(const ValueKey('proposal_edit_amount')), input);
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
        await tester.pump();
        expect(payloads, isEmpty, reason: '非法金额 "$input" 不应触发提交');
        expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsNothing);
        expect(find.text(error), findsOneWidget, reason: '金额 "$input" 应提示：$error');
        expect(_editableText(tester, 'proposal_edit_amount'), input, reason: '校验失败保留用户原始输入');
      }

      await expectRejected('0', '金额必须大于 0');
      await expectRejected('0.00', '金额必须大于 0');
      await expectRejected('-5', '金额必须大于 0');
      await expectRejected('12.345', '金额最多保留两位小数');
      await expectRejected('abc', '请输入有效金额（数字，最多两位小数）');
      await expectRejected('', '请填写金额');
      expect(payloads, isEmpty);

      // 修正后同一张卡可以正常提交。
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_amount')), '30');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      await tester.pump();
      expect(payloads, hasLength(1));
      expect(payloads.single['amount'], 30.0);
      final summary = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
      expect(summary, contains('¥30.00'));
    });

    testWidgets('分类为空 / 日期非法被拦截', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          onSubmit: (edited) async => payloads.add(edited),
        ),
      );

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_category')), '   ');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      expect(payloads, isEmpty);
      expect(find.text('请填写分类'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_category')), '餐饮');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_occurred_at')), '2026-02-30');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      expect(payloads, isEmpty);
      expect(find.text('日期无效'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_occurred_at')), '2026-02-28');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      await tester.pump();
      expect(payloads, hasLength(1));
      expect(payloads.single['occurred_at'], '2026-02-28');
    });

    testWidgets('提交中 loading 防重；失败保留编辑值可重试；成功后显示回执', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      Completer<void>? gate;
      var calls = 0;
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          proposalId: 'p1',
          onSubmit: (edited) {
            calls++;
            payloads.add(edited);
            if (calls == 1) {
              gate = Completer<void>();
              return gate!.future;
            }
            return Future<void>.value();
          },
        ),
      );

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_amount')), '66.6');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_category')), '购物');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_note')), '新外套');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();

      // 提交中：按钮禁用、文案“提交中…”，再次点按不会重复提交。
      expect(calls, 1);
      expect(find.text('提交中…'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('proposal_edit_submit'))).onPressed,
        isNull,
      );
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')), warnIfMissed: false);
      await tester.pump();
      expect(calls, 1, reason: '提交中再次点按不应重复调用 onSubmit');
      expect(_editableText(tester, 'proposal_edit_amount'), '66.60');
      expect(_editableText(tester, 'proposal_edit_category'), '购物');

      // 第一次失败：显示错误、保留编辑值、按钮恢复可点（重试提交）。
      gate!.completeError(ApiException(500, '服务器开小差了'));
      await tester.pump();
      await tester.pump();

      final errorText = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_error'))).data!;
      expect(errorText, contains('提交失败'));
      expect(errorText, contains('服务器开小差了'));
      expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsNothing);
      expect(_editableText(tester, 'proposal_edit_amount'), '66.60');
      expect(_editableText(tester, 'proposal_edit_category'), '购物');
      expect(_editableText(tester, 'proposal_edit_note'), '新外套');
      expect(find.text('重试提交'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('proposal_edit_submit'))).onPressed,
        isNotNull,
      );

      // 重试成功：payload 与第一次完全一致（保留的编辑值），成功态显示回执。
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      await tester.pump();
      expect(calls, 2);
      expect(payloads[0], payloads[1]);
      expect(payloads[1]['amount'], 66.6);
      expect(payloads[1]['category'], '购物');
      expect(payloads[1]['note'], '新外套');
      expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsOneWidget);
      expect(find.text('已提交 · 回执已生成'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_error')), findsNothing);
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
    });

    testWidgets('已提交状态展示服务端回执 id；撤销失败可重试，撤销成功显示已撤销并保留回执', (tester) async {
      var undoCalls = 0;
      var undoFails = true;
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          proposalId: 'p1',
          status: 'committed',
          resultId: 'act_42',
          onSubmit: (_) async {},
          onUndo: () async {
            undoCalls++;
            if (undoFails) throw ApiException(500, 'undo boom');
          },
        ),
      );

      expect(find.text('已提交 · 回执 #act_42'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
      expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);
      final summary = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
      expect(summary, contains('¥12.00'));
      expect(summary, contains('餐饮'));

      await tester.tap(find.byKey(const ValueKey('proposal_edit_undo')));
      await tester.pump();
      await tester.pump();
      expect(undoCalls, 1);
      expect(find.byKey(const ValueKey('proposal_edit_undo_error')), findsOneWidget);
      expect(find.textContaining('撤销失败'), findsOneWidget);
      expect(find.text('已提交 · 回执 #act_42'), findsOneWidget);

      undoFails = false;
      await tester.tap(find.byKey(const ValueKey('proposal_edit_undo')));
      await tester.pump();
      await tester.pump();
      expect(undoCalls, 2);
      expect(find.text('已撤销 · 回执已保留'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_receipt')), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
      expect(find.byKey(const ValueKey('proposal_edit_undo_error')), findsNothing);
    });

    testWidgets('undo 状态初始只读显示已撤销；无 onUndo 时不显示撤销入口', (tester) async {
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          status: 'undone',
          resultId: 'act_7',
          onSubmit: (_) async {},
          onUndo: () async {},
        ),
      );
      expect(find.text('已撤销 · 回执已保留'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);

      await _pumpCard(
        tester,
        ProposalEditCard(
          action: _txAction(),
          status: 'committed',
          resultId: 'act_8',
          onSubmit: (_) async {},
        ),
      );
      expect(find.text('已提交 · 回执 #act_8'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_undo')), findsNothing);
    });

    testWidgets('待办提案：标题必填、截止日期可留空、备注可清空；payload 保留原类型', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: <String, dynamic>{
            'type': 'todo',
            'title': '买牛奶',
            'due_date': '2026-12-25',
            'note': '',
            'priority': 'high',
          },
          proposalId: 'todo-1',
          onSubmit: (edited) async => payloads.add(edited),
        ),
      );

      expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);
      expect(find.byKey(const ValueKey('proposal_edit_category')), findsNothing);
      expect(_editableText(tester, 'proposal_edit_title'), '买牛奶');
      expect(_editableText(tester, 'proposal_edit_due_date'), '2026-12-25');

      // 标题清空被拦截。
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_title')), '   ');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      expect(payloads, isEmpty);
      expect(find.text('请填写标题'), findsOneWidget);

      // 截止日期格式非法被拦截。
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_title')), ' 买酸奶 ');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_due_date')), '明天');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      expect(payloads, isEmpty);
      expect(find.text('日期格式应为 YYYY-MM-DD'), findsOneWidget);

      // 清空截止日期、填写备注后提交。
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_due_date')), '');
      await tester.enterText(find.byKey(const ValueKey('proposal_edit_note')), ' 超市顺路买 ');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();
      await tester.pump();

      expect(payloads, hasLength(1));
      final payload = payloads.single;
      expect(payload['type'], 'todo');
      expect(payload['priority'], 'high');
      expect(payload['title'], '买酸奶');
      expect(payload['note'], '超市顺路买');
      expect(payload.containsKey('due_date'), isFalse, reason: '清空的可选日期应从 payload 中移除');
      expect(payload.containsKey('amount'), isFalse);
      final summary = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
      expect(summary, contains('买酸奶'));
      expect(summary, contains('超市顺路买'));
    });

    testWidgets('报销提案：以元编辑、按分提交（expected_amount_cents），显示两位小数', (tester) async {
      final payloads = <Map<String, dynamic>>[];
      Completer<void>? gate;
      await _pumpCard(
        tester,
        ProposalEditCard(
          action: <String, dynamic>{
            'type': 'reimbursement',
            'expected_amount_cents': 12345,
            'note': '差旅',
          },
          proposalId: 'reimb-1',
          onSubmit: (edited) {
            payloads.add(edited);
            gate = Completer<void>();
            return gate!.future;
          },
        ),
      );

      expect(find.byKey(const ValueKey('proposal_edit_amount')), findsOneWidget);
      expect(_editableText(tester, 'proposal_edit_amount'), '123.45');

      await tester.enterText(find.byKey(const ValueKey('proposal_edit_amount')), '200.5');
      await tester.tap(find.byKey(const ValueKey('proposal_edit_submit')));
      await tester.pump();

      expect(payloads, hasLength(1));
      final payload = payloads.single;
      expect(payload['type'], 'reimbursement');
      expect(payload['expected_amount_cents'], 20050);
      expect(payload.containsKey('amount'), isFalse);
      // 提交中：金额已按两位小数规范化显示（与按分提交的 payload 20050 一致）。
      expect(_editableText(tester, 'proposal_edit_amount'), '200.50');

      gate!.complete();
      await tester.pump();
      await tester.pump();

      final summary = tester.widget<Text>(find.byKey(const ValueKey('proposal_edit_summary'))).data!;
      expect(summary, contains('¥200.50'));
    });

    testWidgets('无 onSubmit 时只读展示（有字段但无提交按钮）；未知类型无字段也可展示', (tester) async {
      await _pumpCard(
        tester,
        ProposalEditCard(action: <String, dynamic>{'type': 'custom_thing', 'foo': 'bar'}),
      );
      expect(find.byKey(const ValueKey('proposal_edit_submit')), findsNothing);
      expect(find.text('该提案暂无可编辑字段，可直接确认提交。'), findsOneWidget);
      expect(find.byKey(const ValueKey('proposal_edit_amount')), findsNothing);
    });
  });
}

/// 让 stop 抛出 PlatformException 的包装引擎，用于验证降级路径。
class _StopThrowsEngine implements SpeechEngine {
  _StopThrowsEngine(this.inner);

  final _FakeSpeechEngine inner;

  @override
  bool get isSupported => inner.isSupported;
  @override
  bool get isAvailable => inner.isAvailable;
  @override
  bool get isListening => inner.isListening;

  @override
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  }) =>
      inner.initialize(onError: onError, onStatus: onStatus);

  @override
  Future<bool> hasPermission() => inner.hasPermission();

  @override
  Future<void> listen({
    required SpeechEngineResultCallback onResult,
    String? localeId,
    Duration listenFor = const Duration(seconds: 30),
    Duration pauseFor = const Duration(seconds: 3),
  }) =>
      inner.listen(onResult: onResult, localeId: localeId, listenFor: listenFor, pauseFor: pauseFor);

  @override
  Future<void> stop() async {
    throw PlatformException(code: 'error', message: 'stop failed');
  }

  @override
  Future<void> cancel() => inner.cancel();
}
