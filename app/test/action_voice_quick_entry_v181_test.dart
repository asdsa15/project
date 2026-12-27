// F2 收集箱快速录入语音：
// - 识别文字只填入/追加到输入框，保留原文、可校对修改，绝不自动提交；
// - 麦克风被拒/引擎不可用时保留原有失败提示，仍可继续手输并正常存入；
// - 听写中可取消、识别后可撤销，均恢复到听写前原文，迟到结果被丢弃；
// - 「存入」仍是唯一提交入口，只写一次；
// - 窄屏 + 大字体下不溢出。
// 全部使用 fake SpeechEngine，不触碰真实麦克风/网络。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/action_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/voice_input_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSpeechEngine implements SpeechEngine {
  @override
  bool isSupported = true;

  @override
  bool isAvailable = false;

  @override
  bool isListening = false;

  bool initResult = true;
  bool permission = true;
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

  @override
  Future<bool> initialize({
    required SpeechEngineErrorCallback onError,
    required SpeechEngineStatusCallback onStatus,
  }) async {
    initializeCalls++;
    errorCallback = onError;
    statusCallback = onStatus;
    if (initError != null) throw initError!;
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
  void emitError(String code, {bool permanent = false}) =>
      errorCallback?.call(code, permanent);
  void emitStatus(String status) => statusCallback?.call(status);
}

Future<AppState> _freshState() async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  state.apiKey = 'test-key';
  return state;
}

const _fieldKey = ValueKey('inbox-quick-input');
const _voiceKey = ValueKey('inbox-quick-voice');
const _undoKey = ValueKey('inbox-quick-voice-undo');
const _dialogTitle = '记入收集箱（支持文字 / 链接 / 图片）';

String _fieldText(WidgetTester tester) {
  final field = tester.widget<TextField>(find.byKey(_fieldKey));
  return field.controller!.text;
}

Future<void> _pumpAndOpen(
  WidgetTester tester,
  AppState state,
  VoiceInputService service, {
  Size physicalSize = const Size(1080, 2400),
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = physicalSize;
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child ?? const SizedBox.shrink(),
      ),
      home: ActionPage(state: state, initialTab: 3, voiceService: service),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('inbox-empty-add')));
  await tester.pumpAndSettle();
  expect(find.text(_dialogTitle), findsOneWidget);
  expect(find.byKey(_fieldKey), findsOneWidget);
  expect(find.byKey(_voiceKey), findsOneWidget);
}

/// 点麦克风开始听写（听写中脉动动画会持续请求帧，不能用 pumpAndSettle）。
Future<void> _startVoice(WidgetTester tester, _FakeSpeechEngine engine) async {
  final before = engine.listenCalls;
  await tester.tap(find.byKey(_voiceKey));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 30));
  expect(engine.listenCalls, before + 1);
  expect(find.byKey(const ValueKey('voice_input_pulse')), findsOneWidget);
  expect(find.text('取消语音'), findsOneWidget);
}

void main() {
  testWidgets('识别文字只追加到输入框：不自动提交；可校对修改；点存入只写一次', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine();
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    // 已有手输原文：语音只追加，不覆盖。
    await tester.enterText(find.byKey(_fieldKey), '原文：');
    await tester.pump();
    expect(_fieldText(tester), '原文：');

    await _startVoice(tester, engine);
    expect(find.textContaining('不会自动提交'), findsOneWidget);

    engine.emitPartial('明天');
    await tester.pump();
    expect(_fieldText(tester), '原文：明天');
    expect(state.inbox, isEmpty, reason: '识别中绝不自动提交');
    expect(find.text(_dialogTitle), findsOneWidget);
    expect(find.text('撤销语音'), findsNothing, reason: '听写中提供取消语音');

    engine.emitPartial('明天上午十点');
    await tester.pump();
    expect(_fieldText(tester), '原文：明天上午十点');
    expect(state.inbox, isEmpty);

    // 点麦克风结束听写，引擎随后补 final（覆盖 partial，不重复追加）。
    await tester.tap(find.byKey(_voiceKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(engine.stopCalls, 1);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    engine.emitFinal('明天上午十点开会');
    await tester.pump();
    expect(_fieldText(tester), '原文：明天上午十点开会');
    expect(state.inbox, isEmpty, reason: 'final 到达也不自动提交');
    expect(find.text('撤销语音'), findsOneWidget);

    // 识别后仍可键盘修改校对；修改不触发任何提交。
    await tester.enterText(find.byKey(_fieldKey), '原文：明天上午十点开会（带资料）');
    await tester.pump();
    expect(_fieldText(tester), '原文：明天上午十点开会（带资料）');
    expect(state.inbox, isEmpty, reason: '校对编辑不触发提交');

    // 存入是唯一提交：只写一次，内容为校对后的文本。
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '原文：明天上午十点开会（带资料）');
    expect(find.text(_dialogTitle), findsNothing);
  });

  testWidgets('未收到 partial 就停止：随后到达的 final 仍追加到原文，可撤销且不提交', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine();
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    await tester.enterText(find.byKey(_fieldKey), '听写前原文');
    await tester.pump();

    // 开始听写，但引擎一个 partial 都还没返回。
    await _startVoice(tester, engine);
    expect(_fieldText(tester), '听写前原文');

    // 立即停止：按钮先回调 listening=false，服务此时仍在等待引擎补发 final。
    await tester.tap(find.byKey(_voiceKey));
    await tester.pump();
    expect(engine.stopCalls, 1);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);

    // 迟到 final 仍必须以原文为前缀，不能覆盖掉手输内容。
    engine.emitFinal('直接说出的内容');
    await tester.pump();
    expect(_fieldText(tester), '听写前原文直接说出的内容');
    expect(state.inbox, isEmpty, reason: 'final 到达也不自动提交');
    expect(find.text('撤销语音'), findsOneWidget);
    expect(find.text(_dialogTitle), findsOneWidget);

    // 撤销恢复原文，仍可手改；只有「存入」才提交一次。
    await tester.tap(find.byKey(_undoKey));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(_fieldText(tester), '听写前原文');
    expect(find.text('撤销语音'), findsNothing);
    expect(state.inbox, isEmpty);

    await tester.enterText(find.byKey(_fieldKey), '听写前原文（撤销后手改）');
    await tester.pump();
    expect(state.inbox, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '听写前原文（撤销后手改）');
  });

  testWidgets('麦克风权限被拒：沿用原提示、不进入录音，仍可手输并只存入一次', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine()
      ..initResult = false
      ..permission = false;
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    await tester.enterText(find.byKey(_fieldKey), '先用键盘写一点');
    await tester.pump();
    await tester.tap(find.byKey(_voiceKey));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('没有麦克风或语音识别权限，请在系统设置中允许后重试，也可以直接打字输入'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(engine.listenCalls, 0);
    expect(find.text('撤销语音'), findsNothing);
    expect(find.text('取消语音'), findsNothing);
    expect(find.text(_dialogTitle), findsOneWidget, reason: '失败不关闭对话框');

    // 失败后仍可继续手填。
    await tester.enterText(find.byKey(_fieldKey), '先用键盘写一点，权限被拒后继续手填');
    await tester.pump();
    expect(_fieldText(tester), '先用键盘写一点，权限被拒后继续手填');
    expect(state.inbox, isEmpty);

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '先用键盘写一点，权限被拒后继续手填');
  });

  testWidgets('语音引擎不可用：沿用原提示、仍可手输并正常存入', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine()..initResult = false;
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    await tester.tap(find.byKey(_voiceKey));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('当前设备没有可用的语音识别引擎，请直接打字输入'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(engine.listenCalls, 0);
    expect(tester.takeException(), isNull);

    await tester.enterText(find.byKey(_fieldKey), '引擎不可用时键盘照常可用');
    await tester.pump();
    expect(_fieldText(tester), '引擎不可用时键盘照常可用');
    expect(state.inbox, isEmpty);

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '引擎不可用时键盘照常可用');
  });

  testWidgets('取消语音/撤销语音都恢复听写前原文；迟到 final 被丢弃；之后仍可手改提交', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine();
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    await tester.enterText(find.byKey(_fieldKey), '听写前的原文');
    await tester.pump();

    // 1) 听写中取消：丢弃 partial 并恢复原文。
    await _startVoice(tester, engine);
    engine.emitPartial('会议纪要');
    await tester.pump();
    expect(_fieldText(tester), '听写前的原文会议纪要');
    expect(find.text('取消语音'), findsOneWidget);

    await tester.tap(find.byKey(_undoKey));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(_fieldText(tester), '听写前的原文');
    expect(engine.cancelCalls, greaterThanOrEqualTo(1));
    expect(service.isListening, isFalse);
    expect(find.text('取消语音'), findsNothing);
    expect(find.text('撤销语音'), findsNothing);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(state.inbox, isEmpty);

    // 取消后引擎迟到的识别结果不能写回，也不能触发提交。
    engine.emitFinal('迟到的识别结果');
    await tester.pump();
    expect(_fieldText(tester), '听写前的原文');
    expect(state.inbox, isEmpty);

    // 2) 听写结束并得到 final 后撤销：恢复听写前原文。
    await _startVoice(tester, engine);
    engine.emitPartial('语音结果');
    await tester.pump();
    expect(_fieldText(tester), '听写前的原文语音结果');
    await tester.tap(find.byKey(_voiceKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    engine.emitFinal('语音结果完整版');
    await tester.pump();
    expect(_fieldText(tester), '听写前的原文语音结果完整版');
    expect(find.text('撤销语音'), findsOneWidget);
    expect(state.inbox, isEmpty, reason: 'final 不触发提交');

    await tester.tap(find.byKey(_undoKey));
    await tester.pumpAndSettle();
    expect(_fieldText(tester), '听写前的原文');
    expect(find.text('撤销语音'), findsNothing);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(state.inbox, isEmpty);

    // 3) 撤销后仍可正常手改，并且只有点「存入」才提交一次。
    await tester.enterText(find.byKey(_fieldKey), '听写前的原文（手改）');
    await tester.pump();
    expect(state.inbox, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '听写前的原文（手改）');
  });

  testWidgets('听写中出错：保留已填入部分与撤销入口，仍可手填', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine();
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    await _pumpAndOpen(tester, state, service);

    await tester.enterText(find.byKey(_fieldKey), '原文');
    await tester.pump();
    await _startVoice(tester, engine);
    engine.emitPartial('说了一半');
    await tester.pump();
    expect(_fieldText(tester), '原文说了一半');

    // 引擎中途报错（非永久性）：原有失败提示出现，脉动停止，不自动提交。
    engine.emitError('error_unknown');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('语音输入出了点问题，请重试或直接打字输入'), findsOneWidget);
    expect(find.byKey(const ValueKey('voice_input_pulse')), findsNothing);
    expect(state.inbox, isEmpty);
    expect(find.text(_dialogTitle), findsOneWidget);
    // 已填入的文字保留可编辑；仍有撤销入口返回听写前原文。
    expect(_fieldText(tester), '原文说了一半');
    expect(find.text('撤销语音'), findsOneWidget);

    await tester.enterText(find.byKey(_fieldKey), '原文说了一半，改为手填');
    await tester.pump();
    expect(_fieldText(tester), '原文说了一半，改为手填');
    expect(state.inbox, isEmpty);

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '存入'));
    await tester.pumpAndSettle();
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '原文说了一半，改为手填');
  });

  testWidgets('窄屏 + 大字体：语音状态行/撤销/存入不溢出且可用', (tester) async {
    final state = await _freshState();
    addTearDown(state.dispose);
    final engine = _FakeSpeechEngine();
    final service = VoiceInputService(engine: engine);
    addTearDown(service.dispose);
    // 320 x 640 逻辑像素 + 2 倍字号。
    await _pumpAndOpen(
      tester,
      state,
      service,
      physicalSize: const Size(960, 1920),
      textScale: 2.0,
    );
    expect(tester.takeException(), isNull);

    await tester.enterText(find.byKey(_fieldKey), '大字体原文');
    await tester.pump();
    await _startVoice(tester, engine);
    expect(tester.takeException(), isNull);
    engine.emitPartial('语音识别');
    await tester.pump();
    expect(_fieldText(tester), '大字体原文语音识别');
    expect(tester.takeException(), isNull);
    engine.emitFinal('语音识别结果');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(_fieldText(tester), '大字体原文语音识别结果');
    expect(tester.takeException(), isNull);

    await tester.ensureVisible(find.byKey(_undoKey));
    await tester.pumpAndSettle();
    expect(find.text('撤销语音'), findsOneWidget);
    expect(tester.takeException(), isNull);
    final save = find.widgetWithText(FilledButton, '存入');
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(state.inbox.length, 1);
    expect(state.inbox.single['content'], '大字体原文语音识别结果');
  });
}
