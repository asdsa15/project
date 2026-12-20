import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/focus_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/common/common.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只记录 saveFocusSession 调用并更新内存列表，不触发网络/SharedPreferences。
// -----------------------------------------------------------------------------

class _FakeFocusState extends AppState {
  _FakeFocusState({List<Map<String, dynamic>>? sessions}) {
    focusSessions = sessions ?? <Map<String, dynamic>>[];
  }

  /// 每次 saveFocusSession 的调用参数（命名参数原样记录）。
  final List<Map<String, dynamic>> savedCalls = <Map<String, dynamic>>[];

  /// 前 N 次调用抛错（模拟保存失败）；成功后不再抛。
  int failNext = 0;
  Object saveError = Exception('网络不可用');

  /// 保存成功后是否把记录插入 focusSessions（模拟真实 AppState 的乐观更新）。
  bool addToList = true;
  bool notifyOnSave = true;

  @override
  Future<void> saveFocusSession({
    String? task,
    required DateTime startedAt,
    required DateTime endedAt,
    required int durationSec,
    String? note,
  }) async {
    savedCalls.add(<String, dynamic>{
      'task': task,
      'startedAt': startedAt,
      'endedAt': endedAt,
      'durationSec': durationSec,
      'note': note,
    });
    if (failNext > 0) {
      failNext--;
      throw saveError;
    }
    if (addToList) {
      final row = <String, dynamic>{
        'id': 'focus-${savedCalls.length}',
        'task': task,
        'started_at': startedAt.toUtc().toIso8601String(),
        'ended_at': endedAt.toUtc().toIso8601String(),
        'duration_sec': durationSec,
        'note': note,
      };
      focusSessions = <Map<String, dynamic>>[row, ...focusSessions];
      if (notifyOnSave) notifyListeners();
    }
  }
}

// -----------------------------------------------------------------------------
// 原生通道 mock（NativeBridge 是静态方法，直接 mock 方法通道）
// -----------------------------------------------------------------------------

const MethodChannel _nativeChannel = MethodChannel('com.lifeos/native');
late List<MethodCall> _nativeCalls;
late bool _notificationGranted;

List<MethodCall> _callsOf(String method) =>
    _nativeCalls.where((c) => c.method == method).toList();

/// 兼容 NativeBridge 内部把参数编码成 Map 或 List 两种写法。
Map<String, dynamic> _alarmArgs(MethodCall call) {
  final raw = call.arguments;
  if (raw is Map) {
    final m = Map<String, dynamic>.from(raw);
    return <String, dynamic>{
      'atMillis':
          m['atMillis'] ??
          m['at_millis'] ??
          m['at'] ??
          m['when'] ??
          m['millis'],
      'title': m['title'],
      'body': m['body'],
    };
  }
  if (raw is List) {
    return <String, dynamic>{
      'atMillis': raw.isNotEmpty ? raw[0] : null,
      'title': raw.length > 1 ? raw[1] : null,
      'body': raw.length > 2 ? raw[2] : null,
    };
  }
  return <String, dynamic>{};
}

// -----------------------------------------------------------------------------
// 可控时钟 + 通用辅助
// -----------------------------------------------------------------------------

class _Clock {
  _Clock(this.value);

  DateTime value;

  void advance(Duration d) => value = value.add(d);
}

/// 推进注入时钟并推进 FakeAsync（每秒 tick 由 pump 的时长触发）。
Future<void> _advance(WidgetTester tester, _Clock clock, Duration d) async {
  clock.advance(d);
  await tester.pump(d);
  await tester.pump();
}

Future<_Clock> _pumpPage(
  WidgetTester tester,
  _FakeFocusState state, {
  DateTime? start,
  double textScale = 1.0,
  Size logicalSize = const Size(390, 844),
}) async {
  tester.view.physicalSize = logicalSize * 3.0;
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final clock = _Clock(start ?? DateTime(2026, 12, 20, 10, 0, 0));
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(textScale)),
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: FocusPage(state: state, now: () => clock.value),
    ),
  );
  await tester.pump();
  return clock;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

/// 反复 pump 直到 finder 出现（用于等待 SnackBar 队列/入场动画）。
Future<void> _pumpUntil(
  WidgetTester tester,
  Finder finder, {
  int maxPumps = 24,
  Duration step = const Duration(milliseconds: 500),
}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (finder.evaluate().isNotEmpty) return;
    await tester.pump(step);
  }
}

/// 卸载页面（触发 dispose 取消定时器/闹钟），并让 SnackBar 计时器走完。
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 6));
}

/// 模拟切到后台（新版 Flutter 会断言生命周期状态跳变必须逐级进行）。
void _enterBackground(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
}

/// 模拟回到前台（hidden → inactive → resumed）。
void _enterForeground(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

void main() {
  setUp(() {
    _nativeCalls = <MethodCall>[];
    _notificationGranted = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, (call) async {
          _nativeCalls.add(call);
          switch (call.method) {
            case 'scheduleFocusAlarm':
              return true;
            case 'cancelFocusAlarm':
              return null;
            case 'hasNotificationPermission':
              return _notificationGranted;
            case 'openNotificationSettings':
              return null;
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
  });

  testWidgets('初始：显示 25:00、默认 25 分钟选中、空历史用 AppEmptyState、只有开始按钮', (
    tester,
  ) async {
    final state = _FakeFocusState();
    await _pumpPage(tester, state);

    expect(find.text('专注计时'), findsOneWidget);
    expect(find.text('25:00'), findsOneWidget);
    expect(find.text(kFocusFootnote), findsOneWidget);

    // 预设 chips：15 / 25 / 45 / 60 分钟，默认 25 选中。
    for (final m in <int>[15, 25, 45, 60]) {
      final chipFinder = find.widgetWithText(ChoiceChip, '$m 分钟');
      expect(chipFinder, findsOneWidget);
      final chip = tester.widget<ChoiceChip>(chipFinder);
      expect(chip.selected, m == 25);
      expect(chip.onSelected, isNotNull);
    }
    expect(find.byType(TextField), findsOneWidget);

    // 空历史：公共空态组件。
    expect(find.byType(AppEmptyState), findsOneWidget);
    expect(find.text('最近专注记录'), findsOneWidget);
    expect(find.text('还没有专注记录'), findsOneWidget);

    // 初始按钮只有「开始」。
    expect(find.widgetWithText(FilledButton, '开始'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('继续'), findsNothing);
    expect(find.text('提前完成'), findsNothing);
    expect(find.text('放弃'), findsNothing);
    expect(find.text('重试保存'), findsNothing);
    // 还没开始：不排闹钟、不保存。
    expect(_callsOf('scheduleFocusAlarm'), isEmpty);
    expect(state.savedCalls, isEmpty);

    await _unmount(tester);
  });

  testWidgets('切换时长预设：45/15/60 分钟立即更新大字显示，开始后锁定不可切换', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(ChoiceChip, '45 分钟'));
    expect(find.text('45:00'), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '45 分钟'))
          .selected,
      isTrue,
    );
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '25 分钟'))
          .selected,
      isFalse,
    );

    await _tap(tester, find.widgetWithText(ChoiceChip, '15 分钟'));
    expect(find.text('15:00'), findsOneWidget);

    await _tap(tester, find.widgetWithText(ChoiceChip, '60 分钟'));
    expect(find.text('60:00'), findsOneWidget);

    // 选择 60 分钟后开始：闹钟应为开始时刻 + 3600s。
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    expect(find.text('专注中'), findsOneWidget);
    final alarmCalls = _callsOf('scheduleFocusAlarm');
    expect(alarmCalls.length, 1);
    final args = _alarmArgs(alarmCalls.single);
    expect(args['title'], '专注结束');
    expect(args['body'], '专注时间到了');
    expect(
      args['atMillis'],
      clock.value.add(const Duration(seconds: 3600)).millisecondsSinceEpoch,
    );

    // 开始后 chips 与任务输入框锁定。
    for (final m in <int>[15, 25, 45, 60]) {
      final chip = tester.widget<ChoiceChip>(
        find.widgetWithText(ChoiceChip, '$m 分钟'),
      );
      expect(chip.onSelected, isNull);
    }
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

    await _unmount(tester);
  });

  testWidgets('开始后每秒 tick 递减；带任务名时闹钟文案包含任务名', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await tester.enterText(find.byType(TextField), '  背单词  ');
    await tester.pump();
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));

    expect(find.text('专注中'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '暂停'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, '提前完成'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '放弃'), findsOneWidget);
    expect(find.text('25:00'), findsOneWidget);

    final alarmCalls = _callsOf('scheduleFocusAlarm');
    expect(alarmCalls.length, 1);
    final args = _alarmArgs(alarmCalls.single);
    expect(args['title'], '专注结束');
    expect(args['body'], '「背单词」的专注时间到了');
    expect(
      args['atMillis'],
      clock.value.add(const Duration(seconds: 1500)).millisecondsSinceEpoch,
    );
    expect(args['atMillis'], isA<int>());

    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:59'), findsOneWidget);
    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:58'), findsOneWidget);
    await _advance(tester, clock, const Duration(seconds: 4));
    expect(find.text('24:54'), findsOneWidget);

    expect(state.savedCalls, isEmpty);
    await _unmount(tester);
  });

  testWidgets('暂停后显示不动且取消闹钟；继续后从剩余时间恢复并重排闹钟', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 10));
    expect(find.text('24:50'), findsOneWidget);

    await _tap(tester, find.widgetWithText(FilledButton, '暂停'));
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '继续'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm').length, 1);

    // 暂停后时间流逝（1 分钟）不计入，显示保持 24:50。
    await _advance(tester, clock, const Duration(seconds: 5));
    expect(find.text('24:50'), findsOneWidget);
    await _advance(tester, clock, const Duration(seconds: 55));
    expect(find.text('24:50'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm').length, 1);

    // 继续：以当前时刻重排闹钟 = now + 剩余 1490s。
    final resumeAt = clock.value;
    await _tap(tester, find.widgetWithText(FilledButton, '继续'));
    expect(find.text('专注中'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '暂停'), findsOneWidget);
    final alarmCalls = _callsOf('scheduleFocusAlarm');
    expect(alarmCalls.length, 2);
    final args = _alarmArgs(alarmCalls.last);
    expect(args['title'], '专注结束');
    expect(
      args['atMillis'],
      resumeAt.add(const Duration(seconds: 1490)).millisecondsSinceEpoch,
    );

    // 继续后 1 秒：24:49；暂停的 60 秒没有被计入。
    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:49'), findsOneWidget);

    expect(state.savedCalls, isEmpty);
    await _unmount(tester);
  });

  testWidgets('倒计时归零自动结束：保存一次、SnackBar、完成弹窗含今日累计，重复 tick 不重复保存', (
    tester,
  ) async {
    final todayEarlier = DateTime(2026, 12, 20, 8, 30);
    final state = _FakeFocusState(
      sessions: <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'old-today',
          'task': '晨读',
          'started_at': todayEarlier.toUtc().toIso8601String(),
          'ended_at': todayEarlier
              .add(const Duration(minutes: 20))
              .toUtc()
              .toIso8601String(),
          'duration_sec': 1200,
        },
        <String, dynamic>{
          'id': 'old-yesterday',
          'task': '昨天',
          'started_at': todayEarlier
              .subtract(const Duration(days: 1))
              .toUtc()
              .toIso8601String(),
          'duration_sec': 3000,
        },
      ],
    );
    final clock = await _pumpPage(tester, state);
    final startedAt = clock.value;

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    // 一次性推进 25 分钟（模拟长时间只来了一次 tick）。
    await _advance(tester, clock, const Duration(minutes: 25));
    await _pumpUntil(tester, find.text('已记录专注 25 分钟'));

    expect(state.savedCalls.length, 1);
    final call = state.savedCalls.single;
    expect(call['task'], '');
    expect(call['startedAt'], startedAt);
    expect(call['endedAt'], startedAt.add(const Duration(minutes: 25)));
    expect(call['durationSec'], 1500);
    expect(call['note'], '');

    expect(find.text('已记录专注 25 分钟'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm').length, 1);

    // 完成弹窗：本次 25 分钟 · 今日累计 20 + 25 = 45 分钟。
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('专注完成'), findsOneWidget);
    expect(find.text('本次 25 分钟 · 今日累计 45 分钟'), findsOneWidget);

    // 关弹窗后继续推进时间：不再触发保存/闹钟。
    await _tap(tester, find.text('好的'));
    expect(find.byType(AlertDialog), findsNothing);
    await _advance(tester, clock, const Duration(seconds: 30));
    expect(state.savedCalls.length, 1);
    expect(_callsOf('scheduleFocusAlarm').length, 1);
    // 完成后显示「重新开始」。
    expect(find.widgetWithText(FilledButton, '重新开始'), findsOneWidget);

    await _unmount(tester);
  });

  testWidgets('提前完成：立即结束并保存已专注秒数，随后可重新开始', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);
    final startedAt = clock.value;

    // 前后带空格：保存时应 trim 为「写周报」，输入框自身文本不与此重名。
    await tester.enterText(find.byType(TextField), '  写周报  ');
    await tester.pump();
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 90));
    expect(find.text('23:30'), findsOneWidget); // 25:00 - 1:30

    final endingAt = clock.value;
    await _tap(tester, find.widgetWithText(OutlinedButton, '提前完成'));
    await _pumpUntil(tester, find.text('已记录专注 1.5 分钟'));

    expect(state.savedCalls.length, 1);
    final call = state.savedCalls.single;
    expect(call['task'], '写周报');
    expect(call['startedAt'], startedAt);
    expect(call['endedAt'], endingAt);
    expect(call['durationSec'], 90);
    expect(call['note'], '');
    expect(find.text('已记录专注 1.5 分钟'), findsOneWidget);
    expect(find.text('专注完成'), findsOneWidget);
    expect(find.textContaining('本次 1.5 分钟'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm').length, 1);
    expect(find.text('提前完成'), findsNothing);
    expect(find.text('放弃'), findsNothing);

    // 结束后再走时间：不会重复保存。
    await _tap(tester, find.text('好的'));
    await _advance(tester, clock, const Duration(seconds: 10));
    expect(state.savedCalls.length, 1);

    // 历史列表已经出现这条（fake 保存后 notifyListeners）。
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pump();
    expect(find.text('最近专注记录'), findsOneWidget);
    expect(find.text('写周报'), findsOneWidget);
    expect(find.text('1.5 分钟'), findsOneWidget);

    // 重新开始：回到 25:00，预设可再次选择、任务框可编辑。
    await _tap(tester, find.widgetWithText(FilledButton, '重新开始'));
    expect(find.text('25:00'), findsOneWidget);
    expect(find.text('准备开始'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '开始'), findsOneWidget);
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '45 分钟'))
          .onSelected,
      isNotNull,
    );
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    // 重新开始不触发撤销/保存。
    expect(state.savedCalls.length, 1);

    await _unmount(tester);
  });

  testWidgets('保存失败：提示错误、保留记录显示「重试保存」；重试成功后提示并写入历史', (tester) async {
    final state = _FakeFocusState()..failNext = 1;
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 60));
    final endingAt = clock.value;
    await _tap(tester, find.widgetWithText(OutlinedButton, '提前完成'));
    await tester.pump();
    await tester.pump();

    expect(state.savedCalls.length, 1);
    expect(find.widgetWithText(FilledButton, '重试保存'), findsOneWidget);
    expect(find.textContaining('保存失败'), findsWidgets);
    await _pumpUntil(tester, find.textContaining('保存失败：'));
    // 错误卡片与 SnackBar 各显示一处同样的文案。
    expect(find.text('保存失败：网络不可用'), findsWidgets);
    // 失败时没有「已完成」的假象，也没有完成弹窗。
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('本次专注已记录'), findsNothing);

    // 失败后时间继续流逝也不会丢记录，重试按钮一直在。
    await _advance(tester, clock, const Duration(seconds: 5));
    expect(find.widgetWithText(FilledButton, '重试保存'), findsOneWidget);
    expect(state.savedCalls.length, 1);

    // 重试保存：参数与第一次完全一致。
    await _tap(tester, find.widgetWithText(FilledButton, '重试保存'));
    await tester.pump();
    expect(state.savedCalls.length, 2);
    for (final c in state.savedCalls) {
      expect(c['task'], '');
      expect(c['durationSec'], 60);
      expect(c['endedAt'], endingAt);
      expect(c['note'], '');
    }
    expect(find.widgetWithText(FilledButton, '重试保存'), findsNothing);
    expect(find.text('本次专注已记录'), findsOneWidget);
    expect(find.text('专注完成'), findsOneWidget);

    // 失败 SnackBar 先入队，等它退场后成功 SnackBar 会出现。
    await _pumpUntil(tester, find.text('已记录专注 1 分钟'));
    expect(find.text('已记录专注 1 分钟'), findsOneWidget);

    await _unmount(tester);
  });

  testWidgets('保存持续失败：重试仍失败时保留「重试保存」，不重复创建记录', (tester) async {
    final state = _FakeFocusState()..failNext = 99;
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 30));
    await _tap(tester, find.widgetWithText(OutlinedButton, '提前完成'));
    await tester.pump();
    await tester.pump();
    expect(state.savedCalls.length, 1);
    expect(find.widgetWithText(FilledButton, '重试保存'), findsOneWidget);

    await _tap(tester, find.widgetWithText(FilledButton, '重试保存'));
    await tester.pump();
    await tester.pump();
    expect(state.savedCalls.length, 2);
    expect(find.widgetWithText(FilledButton, '重试保存'), findsOneWidget);
    expect(find.text('本次专注已记录'), findsNothing);
    expect(state.focusSessions, isEmpty);

    await _unmount(tester);
  });

  testWidgets('放弃需二次确认：点「再想想」不清空继续计时；确认后重置且不保存、取消闹钟', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 30));
    expect(find.text('24:30'), findsOneWidget);

    // 第一次点放弃：弹确认框。
    await _tap(tester, find.widgetWithText(TextButton, '放弃'));
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('放弃本次专注？'), findsOneWidget);
    expect(find.text('再想想'), findsOneWidget);
    expect(find.text('确认放弃'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm'), isEmpty);

    // 取消：计时未被清空，仍在运行。
    await _tap(tester, find.text('再想想'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('专注中'), findsOneWidget);
    expect(find.text('24:30'), findsOneWidget);
    expect(state.savedCalls, isEmpty);
    expect(_callsOf('cancelFocusAlarm'), isEmpty);
    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:29'), findsOneWidget);

    // 再次放弃并确认。
    await _tap(tester, find.widgetWithText(TextButton, '放弃'));
    expect(find.byType(AlertDialog), findsOneWidget);
    await _tap(tester, find.text('确认放弃'));

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('准备开始'), findsOneWidget);
    expect(find.text('25:00'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '开始'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(_callsOf('cancelFocusAlarm').length, 1);
    expect(state.savedCalls, isEmpty);
    // 重置后 chips 与输入框恢复可用。
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '45 分钟'))
          .onSelected,
      isNotNull,
    );
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);

    // 放弃后时间流逝不会恢复计时，也不会保存。
    await _advance(tester, clock, const Duration(seconds: 5));
    expect(find.text('25:00'), findsOneWidget);
    expect(state.savedCalls, isEmpty);

    await _unmount(tester);
  });

  testWidgets('页面 dispose：取消秒级定时器并调用 NativeBridge.cancelFocusAlarm', (
    tester,
  ) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 2));
    expect(find.text('24:58'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm'), isEmpty);

    // 卸载页面 → dispose。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(_callsOf('cancelFocusAlarm').length, 1);

    // 定时器已随 dispose 取消：之后推进时间不再报 pending timer / 不再保存。
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
    expect(state.savedCalls, isEmpty);
    expect(_callsOf('cancelFocusAlarm').length, 1);
  });

  testWidgets('回到前台（lifecycle resumed）用当前时间重算；后台已到点则自动完成', (tester) async {
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);
    final startedAt = clock.value;

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:59'), findsOneWidget);

    // 模拟切到后台：不触发 tick，时钟直接前进 10 分钟，然后回到前台。
    _enterBackground(tester);
    await tester.pump();
    clock.advance(const Duration(minutes: 10));
    _enterForeground(tester);
    await tester.pump();
    expect(find.text('14:59'), findsOneWidget); // 25:00 - 已计的 1 秒 - 后台 10:00
    expect(state.savedCalls, isEmpty);

    // 再模拟后台超过剩余时间（20 分钟）后回到前台：立即完成并保存。
    _enterBackground(tester);
    await tester.pump();
    clock.advance(const Duration(minutes: 20));
    _enterForeground(tester);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(state.savedCalls.length, 1);
    final call = state.savedCalls.single;
    expect(call['startedAt'], startedAt);
    // 后台共 30 分钟，叠加此前已计的 1 秒；ended_at 为回到前台触发完成的当前时刻。
    expect(
      call['endedAt'],
      startedAt.add(const Duration(minutes: 30, seconds: 1)),
    );
    expect(call['durationSec'], 1500); // 归零后不超过计划时长
    expect(find.text('专注完成'), findsOneWidget);
    expect(find.textContaining('本次 25 分钟'), findsOneWidget);
    expect(_callsOf('cancelFocusAlarm').length, 1);

    await _unmount(tester);
  });

  testWidgets('历史记录：按 started_at 倒序取最近 10 条，跳过已删除，显示任务/时长/日期', (tester) async {
    final rows = <Map<String, dynamic>>[];
    for (var i = 1; i <= 12; i++) {
      final d = DateTime(2026, 12, i, 9, 5);
      rows.add(<String, dynamic>{
        'id': 's$i',
        'task': i == 11 ? '   ' : '任务$i',
        'started_at': d.toUtc().toIso8601String(),
        'ended_at': d.add(Duration(minutes: i)).toUtc().toIso8601String(),
        'duration_sec': 60 * i,
      });
    }
    rows.add(<String, dynamic>{
      'id': 'deleted',
      'task': '已删除记录',
      'started_at': DateTime(2026, 12, 20, 8).toUtc().toIso8601String(),
      'duration_sec': 600,
      'deleted_at': '2026-12-20T09:00:00.000Z',
    });
    final state = _FakeFocusState(sessions: rows);
    // 拉高视口让 10 条历史全部构建出来。
    await _pumpPage(tester, state, logicalSize: const Size(390, 3600));

    // 最近的是 12 号（任务12），一直到 3 号（任务3）；1、2 号被截掉。
    expect(find.text('任务12'), findsOneWidget);
    expect(find.text('未命名专注'), findsOneWidget); // 11 号空任务
    expect(find.text('任务3'), findsOneWidget);
    expect(find.text('任务2'), findsNothing);
    expect(find.text('任务1'), findsNothing);
    expect(find.text('已删除记录'), findsNothing);
    expect(find.byType(AppEmptyState), findsNothing);

    // 倒序：任务12 在任务10 上方，任务10 在任务3 上方。
    expect(
      tester.getTopLeft(find.text('任务12')).dy,
      lessThan(tester.getTopLeft(find.text('任务10')).dy),
    );
    expect(
      tester.getTopLeft(find.text('任务10')).dy,
      lessThan(tester.getTopLeft(find.text('任务3')).dy),
    );

    // 时长与日期格式。
    expect(find.text('12 分钟'), findsOneWidget); // 12 号 720s
    expect(find.text('1 分钟'), findsNothing); // 1 号 60s 被最近 10 条截掉
    // 日期按本地时间显示：2026-12-12 09:05。
    expect(find.text('2026-12-12 09:05'), findsOneWidget);

    await _unmount(tester);
  });

  testWidgets('历史记录边界：空任务显示未命名专注、坏时间显示时间未知、90 秒显示 1.5 分钟', (tester) async {
    final state = _FakeFocusState(
      sessions: <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'a',
          'task': '',
          'started_at': 'not-a-date',
          'duration_sec': 90,
        },
        <String, dynamic>{
          'id': 'b',
          'task': '长任务名' * 12,
          'started_at': DateTime(
            2026,
            12,
            19,
            21,
            30,
          ).toUtc().toIso8601String(),
          'duration_sec': 45 * 60,
        },
      ],
    );
    await _pumpPage(tester, state, logicalSize: const Size(390, 2200));

    expect(find.text('未命名专注'), findsOneWidget);
    expect(find.text('时间未知'), findsOneWidget);
    expect(find.text('1.5 分钟'), findsOneWidget);
    // 1 个预设 chip「45 分钟」+ 1 条历史记录「45 分钟」。
    expect(find.text('45 分钟'), findsNWidgets(2));
    expect(find.byType(AppEmptyState), findsNothing);
    // 有序记录排在有坏时间的记录前面。
    expect(
      tester.getTopLeft(find.textContaining('长任务名')).dy,
      lessThan(tester.getTopLeft(find.text('未命名专注')).dy),
    );
    expect(tester.takeException(), isNull);

    await _unmount(tester);
  });

  testWidgets('通知权限未开启：开始后在页内提示一句，不打断计时', (tester) async {
    _notificationGranted = false;
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    expect(find.textContaining('通知权限未开启'), findsNothing);
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    await tester.pump();
    expect(find.textContaining('通知权限未开启'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '去开启'), findsOneWidget);

    await _advance(tester, clock, const Duration(seconds: 1));
    expect(find.text('24:59'), findsOneWidget);

    // 点「去开启」只调用原生设置入口，不影响计时。
    await _tap(tester, find.widgetWithText(TextButton, '去开启'));
    expect(_callsOf('openNotificationSettings').length, 1);
    expect(find.text('专注中'), findsOneWidget);

    await _unmount(tester);
  });

  testWidgets('原生通道异常（MissingPluginException）不影响计时与保存', (tester) async {
    // 模拟原生端方法不存在：每次调用都异步抛 MissingPluginException（非 PlatformException）。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, (call) async {
          _nativeCalls.add(call);
          throw MissingPluginException('no native implementation');
        });
    final state = _FakeFocusState();
    final clock = await _pumpPage(tester, state);

    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    expect(find.text('专注中'), findsOneWidget);
    await _advance(tester, clock, const Duration(seconds: 60));
    expect(find.text('24:00'), findsOneWidget);

    await _tap(tester, find.widgetWithText(OutlinedButton, '提前完成'));
    await _pumpUntil(tester, find.text('已记录专注 1 分钟'));
    expect(state.savedCalls.length, 1);
    expect(state.savedCalls.single['durationSec'], 60);
    expect(find.text('已记录专注 1 分钟'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await _unmount(tester);
  });

  testWidgets('字号 1.5 倍 + 窄屏：初始/计时中/完成后/长历史均不溢出', (tester) async {
    final longTask = '准备期末考试复习高数第三章与线性代数习题';
    final state = _FakeFocusState(
      sessions: <Map<String, dynamic>>[
        for (var i = 0; i < 3; i++)
          <String, dynamic>{
            'id': 'h$i',
            'task': longTask,
            'started_at': DateTime(
              2026,
              12,
              19 - i,
              23,
              55,
            ).toUtc().toIso8601String(),
            'duration_sec': 1500 + i * 7,
          },
      ],
    );
    final clock = await _pumpPage(
      tester,
      state,
      textScale: 1.5,
      logicalSize: const Size(320, 640),
    );
    expect(tester.takeException(), isNull);

    await tester.enterText(find.byType(TextField), longTask);
    await tester.pump();
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    // 1.5 倍字号下按钮被推到视口外，滚回顶部检查状态与大字的渲染。
    await tester.drag(find.byType(ListView), const Offset(0, 1200));
    await tester.pump();
    expect(find.text('专注中'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await _advance(tester, clock, const Duration(seconds: 5));
    expect(find.text('24:55'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await _tap(tester, find.widgetWithText(OutlinedButton, '提前完成'));
    await _pumpUntil(tester, find.text('已记录专注 0.1 分钟'));
    expect(state.savedCalls.length, 1);
    expect(find.text('已记录专注 0.1 分钟'), findsOneWidget);
    expect(find.text('专注完成'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 弹窗和长历史都在 1.5 倍字号下渲染过一遍。
    await _tap(tester, find.text('好的'));
    await tester.drag(find.byType(ListView), const Offset(0, -900));
    await tester.pump();
    expect(tester.takeException(), isNull);

    await _unmount(tester);
  });
}
