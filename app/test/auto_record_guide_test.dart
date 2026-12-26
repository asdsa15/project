// 自动记账权限引导（v1.6）测试：
// - 原生 JSON 解析与安全默认值、MethodChannel 封装与异常兜底
// - 健康判定 / 横幅触发 / 时间格式化等纯逻辑
// - AutoRecordGuidePage 四步渲染、状态文案、按钮调用、回前台自动刷新、失败提示且不弹窗
// - AutoRecordHealthBanner 展示条件、primaryContainer 风格、跳转引导页、关闭记忆与回前台刷新

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/auto_record_guide_page.dart';
import 'package:lifeos_app/services/capture_health.dart';
import 'package:lifeos_app/theme/tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';

final DateTime _now = DateTime(2026, 12, 20, 18, 0);

const MethodChannel _channel = MethodChannel(kNativeChannelName);

CaptureHealth _health({
  bool available = true,
  bool notificationAccess = true,
  bool batteryIgnored = true,
  bool batterySupported = true,
  String autostart = 'unknown',
  String manufacturer = 'HONOR',
  DateTime? lastEventAt,
  int pendingPayments = 0,
  int pendingReview = 0,
}) {
  return CaptureHealth(
    available: available,
    notificationAccess: notificationAccess,
    batteryOptimizationIgnored: batteryIgnored,
    batteryOptimizationSupported: batterySupported,
    autostartSettingsAvailable: autostart,
    manufacturer: manufacturer,
    lastEventAt: lastEventAt,
    pendingPaymentCount: pendingPayments,
    pendingReviewCount: pendingReview,
  );
}

/// 可编程的 Fake 服务：不经过 MethodChannel，记录各操作调用次数。
class _FakeCaptureHealthService extends CaptureHealthService {
  _FakeCaptureHealthService(this.health);

  CaptureHealth health;
  int fetchCount = 0;
  int openNotificationCalls = 0;
  int openBatteryCalls = 0;
  int openAutostartCalls = 0;
  bool openResult = true;
  bool throwOnFetch = false;
  bool throwOnOpen = false;

  @override
  Future<CaptureHealth> fetch() async {
    fetchCount++;
    if (throwOnFetch) throw StateError('fetch boom');
    return health;
  }

  @override
  Future<bool> openNotificationSettings() async {
    openNotificationCalls++;
    if (throwOnOpen) throw StateError('open notification boom');
    return openResult;
  }

  @override
  Future<bool> openBatteryOptimizationSettings() async {
    openBatteryCalls++;
    if (throwOnOpen) throw StateError('open battery boom');
    return openResult;
  }

  @override
  Future<bool> openAutoStartSettings() async {
    openAutostartCalls++;
    if (throwOnOpen) throw StateError('open autostart boom');
    return openResult;
  }
}

class _FakeBannerStore extends AutoRecordBannerStore {
  _FakeBannerStore(this.value);

  String? value;
  int writes = 0;

  @override
  Future<String?> readDismissed() async => value;

  @override
  Future<void> writeDismissed(String signature) async {
    writes++;
    value = signature;
  }
}

Widget _guideApp(_FakeCaptureHealthService service, {DateTime? now}) {
  return MaterialApp(
    home: AutoRecordGuidePage(service: service, now: () => now ?? _now),
  );
}

Widget _bannerHost(
  _FakeCaptureHealthService service, {
  AutoRecordBannerStore? store,
  DateTime? now,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: AutoRecordHealthBanner(
          service: service,
          store: store ?? _FakeBannerStore(null),
          now: () => now ?? _now,
        ),
      ),
    ),
  );
}

Finder _inStep(String stepKey, String text) => find.descendant(
  of: find.byKey(ValueKey(stepKey)),
  matching: find.text(text),
);

const Key _bannerKey = ValueKey('auto_record_health_banner');

/// 模拟 App 退到后台再回到前台（与 focus_page_test 相同的事件序列）。
Future<void> _backgroundAndResume(
  WidgetTester tester, {
  VoidCallback? whilePaused,
}) async {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
  await tester.pump();
  whilePaused?.call();
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // 1. 原生 JSON 解析与安全默认值
  // =========================================================================
  group('CaptureHealth.fromNative', () {
    test('解析原生 getCaptureHealth 返回的 JSON 字符串', () {
      final ms = DateTime(2026, 12, 20, 17, 50).millisecondsSinceEpoch;
      final health = CaptureHealth.fromNative(
        jsonEncode({
          'notification_access': true,
          'battery_optimization_ignored': true,
          'battery_optimization_supported': true,
          'autostart_settings_available': 'unknown',
          'manufacturer': 'HONOR',
          'last_event_at': ms,
          'pending_payment_count': 2,
          'pending_review_count': 1,
        }),
      );
      expect(health.available, isTrue);
      expect(health.notificationAccess, isTrue);
      expect(health.batteryOptimizationIgnored, isTrue);
      expect(health.batteryOptimizationSupported, isTrue);
      expect(health.autostartSettingsAvailable, 'unknown');
      expect(health.manufacturer, 'HONOR');
      expect(health.lastEventAt?.millisecondsSinceEpoch, ms);
      expect(health.pendingPaymentCount, 2);
      expect(health.pendingReviewCount, 1);
      expect(health.pendingTotal, 3);
    });

    test('last_event_at 为 null 表示从未捕获', () {
      final health = CaptureHealth.fromNative(
        jsonEncode({
          'notification_access': false,
          'battery_optimization_ignored': false,
          'autostart_settings_available': 'unknown',
          'manufacturer': 'Xiaomi',
          'last_event_at': null,
          'pending_payment_count': 0,
          'pending_review_count': 0,
        }),
      );
      expect(health.available, isTrue);
      expect(health.notificationAccess, isFalse);
      expect(health.lastEventAt, isNull);
      expect(health.pendingTotal, 0);
    });

    test('兼容 Map 入参、字符串布尔/数字、ISO-8601 时间', () {
      final health = CaptureHealth.fromNative({
        'notification_access': 'true',
        'battery_optimization_ignored': 1,
        'battery_optimization_supported': 'true',
        'autostart_settings_available': '',
        'manufacturer': '  OPPO  ',
        'last_event_at': '2026-12-20T09:50:00.000Z',
        'pending_payment_count': '4',
        'pending_review_count': 2.9,
      });
      expect(health.available, isTrue);
      expect(health.notificationAccess, isTrue);
      expect(health.batteryOptimizationIgnored, isTrue);
      expect(
        health.lastEventAt?.millisecondsSinceEpoch,
        DateTime.utc(2026, 12, 20, 9, 50).millisecondsSinceEpoch,
      );
      expect(health.autostartSettingsAvailable, 'unknown');
      expect(health.manufacturer, 'OPPO');
      expect(health.pendingPaymentCount, 4);
      expect(health.pendingReviewCount, 2);
    });

    test('缺字段使用安全默认值，负计数归零，非法时间视为未捕获', () {
      final health = CaptureHealth.fromNative({
        'notification_access': true,
        'pending_payment_count': -5,
        'pending_review_count': 'abc',
        'last_event_at': 'not-a-date',
      });
      expect(health.available, isTrue);
      expect(health.notificationAccess, isTrue);
      expect(health.batteryOptimizationIgnored, isFalse);
      expect(health.batteryOptimizationSupported, isTrue);
      expect(health.autostartSettingsAvailable, 'unknown');
      expect(health.manufacturer, '');
      expect(health.lastEventAt, isNull);
      expect(health.pendingPaymentCount, 0);
      expect(health.pendingReviewCount, 0);
    });

    test('异常/空/非 Map 返回值一律回退 unavailable，不抛异常', () {
      for (final bad in <dynamic>[
        null,
        '',
        '   ',
        'not-json',
        '[1, 2, 3]',
        '123',
        42,
        true,
        <Object>[],
      ]) {
        final health = CaptureHealth.fromNative(bad);
        expect(health.available, isFalse, reason: 'payload=$bad');
        expect(health.notificationAccess, isFalse);
        expect(health.batteryOptimizationIgnored, isFalse);
        expect(health.lastEventAt, isNull);
      }
    });

    test('unavailable 工厂是安全默认值', () {
      final health = CaptureHealth.unavailable();
      expect(health.available, isFalse);
      expect(health.notificationAccess, isFalse);
      expect(health.batteryOptimizationIgnored, isFalse);
      expect(health.batteryOptimizationSupported, isFalse);
      expect(health.lastEventAt, isNull);
      expect(health.pendingTotal, 0);
    });
  });

  // =========================================================================
  // 2. MethodChannel 封装与异常兜底
  // =========================================================================
  group('CaptureHealthService（MethodChannel）', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() async {
      messenger.setMockMethodCallHandler(_channel, null);
    });

    test('fetch 调用 getCaptureHealth 并解析 JSON', () async {
      final ms = DateTime(2026, 12, 20, 17, 55).millisecondsSinceEpoch;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        return jsonEncode({
          'notification_access': true,
          'battery_optimization_ignored': false,
          'battery_optimization_supported': true,
          'autostart_settings_available': 'unknown',
          'manufacturer': 'HONOR',
          'last_event_at': ms,
          'pending_payment_count': 1,
          'pending_review_count': 0,
        });
      });
      final health = await CaptureHealthService().fetch();
      expect(calls, ['getCaptureHealth']);
      expect(health.available, isTrue);
      expect(health.notificationAccess, isTrue);
      expect(health.batteryOptimizationIgnored, isFalse);
      expect(health.lastEventAt?.millisecondsSinceEpoch, ms);
      expect(health.pendingPaymentCount, 1);
    });

    test('原生抛出 PlatformException 时返回 unavailable', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        throw PlatformException(code: 'BOOM', message: 'native failed');
      });
      final health = await CaptureHealthService().fetch();
      expect(health.available, isFalse);
      expect(health.notificationAccess, isFalse);
    });

    test('原生返回 null 或非 JSON 文本时返回 unavailable', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async => null);
      expect((await CaptureHealthService().fetch()).available, isFalse);

      messenger.setMockMethodCallHandler(_channel, (call) async => 'garbage');
      expect((await CaptureHealthService().fetch()).available, isFalse);
    });

    test('无插件实现（非 Android / MissingPluginException）时安全降级', () async {
      final service = CaptureHealthService();
      final health = await service.fetch();
      expect(health.available, isFalse);
      expect(await service.isIgnoringBatteryOptimizations(), isFalse);
      expect(await service.openNotificationSettings(), isFalse);
      expect(await service.openBatteryOptimizationSettings(), isFalse);
      expect(await service.openAutoStartSettings(), isFalse);
    });

    test('isIgnoringBatteryOptimizations 透传原生布尔值', () async {
      dynamic reply = true;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        expect(call.method, 'isIgnoringBatteryOptimizations');
        return reply;
      });
      expect(
        await CaptureHealthService().isIgnoringBatteryOptimizations(),
        isTrue,
      );
      reply = false;
      expect(
        await CaptureHealthService().isIgnoringBatteryOptimizations(),
        isFalse,
      );
      reply = 'true';
      expect(
        await CaptureHealthService().isIgnoringBatteryOptimizations(),
        isTrue,
      );
    });

    test('三个设置跳转方法分别调用对应原生方法并返回是否成功派发', () async {
      final calls = <String>[];
      dynamic reply = true;
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        return reply;
      });
      final service = CaptureHealthService();
      expect(await service.openNotificationSettings(), isTrue);
      expect(await service.openBatteryOptimizationSettings(), isTrue);
      expect(await service.openAutoStartSettings(), isTrue);
      expect(calls, [
        'openNotificationSettings',
        'openBatteryOptimizationSettings',
        'openAutoStartSettings',
      ]);

      reply = false;
      expect(await service.openBatteryOptimizationSettings(), isFalse);
    });

    test('设置跳转抛出 PlatformException 时返回 false，不向上抛', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
      });
      final service = CaptureHealthService();
      expect(await service.openNotificationSettings(), isFalse);
      expect(await service.openBatteryOptimizationSettings(), isFalse);
      expect(await service.openAutoStartSettings(), isFalse);
    });
  });

  // =========================================================================
  // 3. 纯逻辑：综合状态、新鲜度、横幅原因、时间格式、厂商指引
  // =========================================================================
  group('纯逻辑判定', () {
    test('autoRecordOverall 覆盖全部状态', () {
      expect(
        autoRecordOverall(_health(available: false), now: _now),
        AutoRecordOverall.unavailable,
      );
      expect(
        autoRecordOverall(
          _health(notificationAccess: false, lastEventAt: _now),
          now: _now,
        ),
        AutoRecordOverall.notificationOff,
      );
      expect(
        autoRecordOverall(
          _health(lastEventAt: _now.subtract(const Duration(hours: 25))),
          now: _now,
        ),
        AutoRecordOverall.stale,
      );
      expect(
        autoRecordOverall(
          _health(batteryIgnored: false, lastEventAt: _now),
          now: _now,
        ),
        AutoRecordOverall.needsKeepAlive,
      );
      expect(
        autoRecordOverall(_health(lastEventAt: null), now: _now),
        AutoRecordOverall.waitingFirstCapture,
      );
      expect(
        autoRecordOverall(
          _health(lastEventAt: _now.subtract(const Duration(hours: 2))),
          now: _now,
        ),
        AutoRecordOverall.healthy,
      );
      // 不支持电池优化的旧系统无需保活白名单。
      expect(
        autoRecordOverall(
          _health(
            batteryIgnored: false,
            batterySupported: false,
            lastEventAt: _now,
          ),
          now: _now,
        ),
        AutoRecordOverall.healthy,
      );
    });

    test('captureFreshness 与 24 小时边界', () {
      expect(
        captureFreshness(_health(available: false), now: _now),
        CaptureFreshness.unknown,
      );
      expect(
        captureFreshness(_health(lastEventAt: null), now: _now),
        CaptureFreshness.never,
      );
      expect(
        captureFreshness(
          _health(lastEventAt: _now.subtract(const Duration(hours: 24))),
          now: _now,
        ),
        CaptureFreshness.fresh,
      );
      expect(
        captureFreshness(
          _health(
            lastEventAt: _now.subtract(const Duration(hours: 24, minutes: 1)),
          ),
          now: _now,
        ),
        CaptureFreshness.stale,
      );
      // 时钟回拨 / 未来时间不算过期。
      expect(
        captureFreshness(
          _health(lastEventAt: _now.add(const Duration(hours: 1))),
          now: _now,
        ),
        CaptureFreshness.fresh,
      );
    });

    test('autoRecordBannerReason 只在需要时触发', () {
      expect(
        autoRecordBannerReason(_health(available: false), now: _now),
        AutoRecordBannerReason.none,
      );
      expect(
        autoRecordBannerReason(
          _health(notificationAccess: false, lastEventAt: null),
          now: _now,
        ),
        AutoRecordBannerReason.notificationOff,
      );
      expect(
        autoRecordBannerReason(_health(lastEventAt: null), now: _now),
        AutoRecordBannerReason.waitingFirstCapture,
      );
      expect(
        autoRecordBannerReason(
          _health(lastEventAt: _now.subtract(const Duration(hours: 3))),
          now: _now,
        ),
        AutoRecordBannerReason.none,
      );
      expect(
        autoRecordBannerReason(
          _health(lastEventAt: _now.subtract(const Duration(hours: 24))),
          now: _now,
        ),
        AutoRecordBannerReason.none,
      );
      expect(
        autoRecordBannerReason(
          _health(lastEventAt: _now.subtract(const Duration(hours: 25))),
          now: _now,
        ),
        AutoRecordBannerReason.stale,
      );
      // 电池未加白名单本身不触发横幅（避免过度打扰）。
      expect(
        autoRecordBannerReason(
          _health(batteryIgnored: false, lastEventAt: _now),
          now: _now,
        ),
        AutoRecordBannerReason.none,
      );
    });

    test('formatCaptureAge', () {
      expect(formatCaptureAge(null, _now), '尚未捕获');
      expect(formatCaptureAge(_now, _now), '刚刚');
      expect(
        formatCaptureAge(_now.subtract(const Duration(seconds: 40)), _now),
        '刚刚',
      );
      expect(
        formatCaptureAge(_now.subtract(const Duration(minutes: 5)), _now),
        '5 分钟前',
      );
      expect(
        formatCaptureAge(_now.subtract(const Duration(minutes: 59)), _now),
        '59 分钟前',
      );
      expect(
        formatCaptureAge(_now.subtract(const Duration(hours: 3)), _now),
        '3 小时前',
      );
      expect(
        formatCaptureAge(
          _now.subtract(const Duration(hours: 23, minutes: 59)),
          _now,
        ),
        '23 小时前',
      );
      expect(
        formatCaptureAge(_now.subtract(const Duration(hours: 24)), _now),
        '1 天前',
      );
      expect(
        formatCaptureAge(_now.subtract(const Duration(days: 3)), _now),
        '3 天前',
      );
      expect(
        formatCaptureAge(_now.add(const Duration(minutes: 5)), _now),
        '刚刚',
      );
    });

    test('formatCaptureTime', () {
      expect(formatCaptureTime(null), '');
      expect(
        formatCaptureTime(DateTime(2026, 12, 20, 9, 5)),
        '2026-12-20 09:05',
      );
      expect(formatCaptureAge(_now, _now), '刚刚');
    });

    test('autostartGuidance 按厂商给出不同指引', () {
      expect(autostartGuidance('HONOR'), contains('应用启动管理'));
      expect(autostartGuidance('HUAWEI'), contains('应用启动管理'));
      expect(autostartGuidance('Xiaomi'), contains('自启动'));
      expect(autostartGuidance('Redmi'), contains('省电策略'));
      expect(autostartGuidance('OPPO'), contains('耗电管理'));
      expect(autostartGuidance('realme'), contains('耗电管理'));
      expect(autostartGuidance('vivo'), contains('后台高耗电'));
      expect(autostartGuidance('SAMSUNG'), contains('从不休眠'));
      expect(autostartGuidance(''), contains('自启动'));
      expect(autostartGuidance('SomeROM'), contains('自启动与后台运行'));
    });

    test('captureAge 负值归零、null 返回 null', () {
      expect(_health(lastEventAt: null).captureAge(_now), isNull);
      expect(
        _health(lastEventAt: _now.subtract(const Duration(minutes: 7)))
            .captureAge(_now),
        const Duration(minutes: 7),
      );
      expect(
        _health(lastEventAt: _now.add(const Duration(minutes: 7)))
            .captureAge(_now),
        Duration.zero,
      );
    });
  });

  // =========================================================================
  // 4. 引导页：四步渲染与各状态文案
  // =========================================================================
  group('AutoRecordGuidePage 渲染', () {
    testWidgets('四步齐全：已开启 + 已加白名单 + 最近有捕获 → 运行正常', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          lastEventAt: _now.subtract(const Duration(minutes: 5)),
          pendingPayments: 2,
          pendingReview: 1,
        ),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      // 整体状态总结
      expect(find.text('自动记账运行正常'), findsOneWidget);
      expect(find.textContaining('最近一次捕获：5 分钟前'), findsWidgets);

      // 四步标题
      expect(find.text('通知使用权'), findsOneWidget);
      expect(find.text('电池优化白名单'), findsOneWidget);
      expect(find.text('自启动 / 后台运行'), findsOneWidget);
      expect(find.text('最近捕获健康'), findsOneWidget);

      // 每步状态
      expect(_inStep('guide_step_notification', '已开启'), findsOneWidget);
      expect(_inStep('guide_step_battery', '已加入白名单'), findsOneWidget);
      expect(_inStep('guide_step_autostart', '需手动确认'), findsOneWidget);
      expect(_inStep('guide_step_capture', '已捕获'), findsOneWidget);

      // 每步都有说明与操作按钮
      for (final key in [
        'guide_action_notification',
        'guide_action_battery',
        'guide_action_autostart',
        'guide_action_capture',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: key);
      }
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('guide_action_capture')),
          matching: find.text('重新检测'),
        ),
        findsOneWidget,
      );

      // 最近捕获的健康细节 + 待处理条数
      expect(
        _inStep(
          'guide_step_capture',
          '最近一次捕获：5 分钟前（2026-12-20 17:55）。自动记账正在正常接收支付通知。\n本机待确认 2 笔，待人工核对 1 笔。',
        ),
        findsOneWidget,
      );
      // 隐私承诺（方案 A.2.5）
      expect(find.textContaining('不保存也不上传通知原文'), findsOneWidget);
      // 厂商指引（默认 HONOR）
      expect(find.textContaining('应用启动管理'), findsOneWidget);
      // 自动检测不弹窗
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('通知未开启 + 未加白名单 + 从未捕获 → 明确提示未开启', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          notificationAccess: false,
          batteryIgnored: false,
          lastEventAt: null,
          manufacturer: 'Xiaomi',
        ),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(find.text('自动记账未开启'), findsOneWidget);
      expect(_inStep('guide_step_notification', '未开启'), findsOneWidget);
      expect(_inStep('guide_step_battery', '未加入白名单'), findsOneWidget);
      expect(_inStep('guide_step_autostart', '需手动确认'), findsOneWidget);
      expect(_inStep('guide_step_capture', '尚未捕获'), findsOneWidget);
      expect(find.textContaining('自启动'), findsWidgets);
      // 厂商指引落在「自启动 / 后台运行」步骤内（小米/红米提示自启动 + 省电策略）。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('guide_step_autostart')),
          matching: find.textContaining('省电策略'),
        ),
        findsOneWidget,
      );
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('超过 24 小时无捕获 → 提示近期暂无新捕获，不判为掉线', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(lastEventAt: _now.subtract(const Duration(hours: 25))),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(find.text('已开启，超过 24 小时暂无新捕获'), findsOneWidget);
      expect(_inStep('guide_step_capture', '近期暂无新捕获'), findsOneWidget);
      expect(find.textContaining('已超过 24 小时没有新的捕获'), findsOneWidget);
      expect(find.textContaining('这不等于掉线'), findsWidgets);
      expect(find.textContaining('可能被系统省电策略限制'), findsNothing);
      expect(
        find.byKey(const ValueKey('auto_record_status_issue')),
        findsNothing,
      );
    });

    testWidgets('已开启且有捕获但未加白名单 → 建议完成保活设置', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          batteryIgnored: false,
          lastEventAt: _now.subtract(const Duration(minutes: 10)),
        ),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(find.text('自动记账已开启，建议完成保活设置'), findsOneWidget);
      expect(_inStep('guide_step_battery', '未加入白名单'), findsOneWidget);
      expect(_inStep('guide_step_capture', '已捕获'), findsOneWidget);
    });

    testWidgets('已开启 + 白名单 + 从未捕获 → 等待第一条支付通知', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(lastEventAt: null, pendingPayments: 0, pendingReview: 0),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(find.text('已开启，等待第一条支付通知'), findsOneWidget);
      expect(_inStep('guide_step_notification', '已开启'), findsOneWidget);
      expect(_inStep('guide_step_capture', '尚未捕获'), findsOneWidget);
      expect(find.textContaining('本机待确认 0 笔，待人工核对 0 笔'), findsOneWidget);
    });

    testWidgets('系统不支持电池优化（旧版本）→ 无需设置且按钮禁用', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          batteryIgnored: false,
          batterySupported: false,
          lastEventAt: _now,
        ),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(_inStep('guide_step_battery', '无需设置'), findsOneWidget);
      expect(find.text('自动记账运行正常'), findsOneWidget);
      final button = tester.widget<FilledButton>(
        find.byKey(const ValueKey('guide_action_battery')),
      );
      expect(button.onPressed, isNull);
    });

    testWidgets('原生数据不可用（非 Android / 通道异常）→ 安全默认 UI，不误报未开启', (tester) async {
      final service = _FakeCaptureHealthService(CaptureHealth.unavailable());
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(find.text('暂时无法读取自动记账状态'), findsOneWidget);
      expect(find.text('自动记账未开启'), findsNothing);
      expect(_inStep('guide_step_notification', '无法读取'), findsOneWidget);
      expect(_inStep('guide_step_battery', '无法读取'), findsOneWidget);
      expect(_inStep('guide_step_autostart', '需手动确认'), findsOneWidget);
      expect(_inStep('guide_step_capture', '无法读取'), findsOneWidget);
      // 不可用时不显示待处理条数
      expect(find.textContaining('本机待确认'), findsNothing);
      // 电池按钮禁用（无法确认支持与否），其余操作仍可点击尝试跳转
      final batteryButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('guide_action_battery')),
      );
      expect(batteryButton.onPressed, isNull);
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('fetch 抛异常 → 页面回退到安全默认，不崩溃', (tester) async {
      final service = _FakeCaptureHealthService(_health())..throwOnFetch = true;
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      expect(service.fetchCount, 1);
      expect(find.text('暂时无法读取自动记账状态'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // 5. 引导页：按钮、刷新、失败提示
  // =========================================================================
  group('AutoRecordGuidePage 交互与刷新', () {
    testWidgets('三个权限按钮分别调用原生跳转；第四个按钮重新检测', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          notificationAccess: false,
          batteryIgnored: false,
          lastEventAt: null,
        ),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();
      expect(service.fetchCount, 1);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_notification')),
      );
      expect(service.openNotificationCalls, 1);
      expect(service.openBatteryCalls, 0);
      expect(service.openAutostartCalls, 0);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_battery')),
      );
      expect(service.openBatteryCalls, 1);

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_autostart')),
      );
      expect(service.openAutostartCalls, 1);

      // 点设置按钮本身不弹窗、不主动 fetch（依赖回前台 resumed 刷新）
      expect(find.byType(AlertDialog), findsNothing);
      expect(service.fetchCount, 1);

      // 第 4 步「重新检测」触发 fetch 并刷新 UI
      service.health = _health(
        lastEventAt: _now.subtract(const Duration(minutes: 1)),
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_capture')),
      );
      expect(service.fetchCount, 2);
      expect(find.text('自动记账运行正常'), findsOneWidget);
      expect(_inStep('guide_step_capture', '已捕获'), findsOneWidget);
      expect(_inStep('guide_step_notification', '已开启'), findsOneWidget);
    });

    testWidgets('从系统设置返回前台（resumed）自动刷新状态，后台期间不请求', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(notificationAccess: false, lastEventAt: null),
      );
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();
      expect(service.fetchCount, 1);
      expect(find.text('自动记账未开启'), findsOneWidget);

      // 用户去系统设置授权：退到后台时不请求，回前台才刷新。
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(service.fetchCount, 1);

      service.health = _health(
        lastEventAt: _now.subtract(const Duration(minutes: 2)),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(service.fetchCount, 2);
      expect(find.text('自动记账运行正常'), findsOneWidget);
      expect(_inStep('guide_step_notification', '已开启'), findsOneWidget);
      expect(_inStep('guide_step_capture', '已捕获'), findsOneWidget);
    });

    testWidgets('下拉刷新（RefreshIndicator）触发重新检测', (tester) async {
      final service = _FakeCaptureHealthService(_health(lastEventAt: null));
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();
      expect(service.fetchCount, 1);

      service.health = _health(
        lastEventAt: _now.subtract(const Duration(minutes: 3)),
      );
      final state = tester.state<RefreshIndicatorState>(
        find.byType(RefreshIndicator),
      );
      final future = state.show();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await future;
      await tester.pumpAndSettle();

      expect(service.fetchCount, 2);
      expect(find.text('自动记账运行正常'), findsOneWidget);
    });

    testWidgets('右上角刷新按钮触发重新检测', (tester) async {
      final service = _FakeCaptureHealthService(_health(lastEventAt: null));
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();
      expect(service.fetchCount, 1);

      service.health = _health(
        lastEventAt: _now.subtract(const Duration(hours: 1)),
      );
      await tester.tap(find.byKey(const ValueKey('guide_refresh')));
      await tester.pumpAndSettle();
      expect(service.fetchCount, 2);
      expect(find.text('自动记账运行正常'), findsOneWidget);
      expect(find.textContaining('1 小时前'), findsWidgets);
    });

    testWidgets('跳转失败（返回 false）→ 只显示 SnackBar，不弹窗', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(notificationAccess: false, lastEventAt: null),
      )..openResult = false;
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_notification')),
      );
      expect(service.openNotificationCalls, 1);
      expect(find.textContaining('无法自动打开系统设置，请手动前往系统设置'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);

      // 让 SnackBar 计时器走完，避免测试结束时仍有挂起 Timer。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法自动打开系统设置'), findsNothing);
    });

    testWidgets('跳转抛异常 → 同样只显示 SnackBar，不崩溃', (tester) async {
      final service = _FakeCaptureHealthService(_health())..throwOnOpen = true;
      await tester.pumpWidget(_guideApp(service));
      await tester.pumpAndSettle();

      await _tapVisible(
        tester,
        find.byKey(const ValueKey('guide_action_battery')),
      );
      expect(service.openBatteryCalls, 1);
      expect(find.textContaining('无法自动打开系统设置'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('窄屏 320 + 1.5 倍字号不溢出', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final service = _FakeCaptureHealthService(
        _health(
          notificationAccess: false,
          batteryIgnored: false,
          lastEventAt: _now.subtract(const Duration(days: 2)),
          pendingPayments: 12,
          pendingReview: 3,
          manufacturer: 'HONOR',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!,
          ),
          home: AutoRecordGuidePage(service: service, now: () => _now),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final scrollable = find.byType(SingleChildScrollView);
      await tester.drag(scrollable, const Offset(0, -900), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.drag(scrollable, const Offset(0, -900), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('最近捕获健康'), findsOneWidget);
    });
  });

  // =========================================================================
  // 6. 健康横幅
  // =========================================================================
  group('AutoRecordHealthBanner', () {
    testWidgets('通知未开启 → 显示 primaryContainer 横幅，点「去开启」进入引导页', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(notificationAccess: false, lastEventAt: null),
      );
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();

      expect(find.byKey(_bannerKey), findsOneWidget);
      expect(find.text('自动记账未开启'), findsOneWidget);
      expect(find.text('去开启'), findsOneWidget);

      final context = tester.element(find.byKey(_bannerKey));
      final cs = Theme.of(context).colorScheme;
      final container = tester.widget<Container>(find.byKey(_bannerKey));
      final decoration = container.decoration! as BoxDecoration;
      expect(decoration.color, cs.primaryContainer);
      // DS 2.0 控件圆角 token（kRadiusControl = 14），不再写死旧值 12。
      expect(decoration.borderRadius, BorderRadius.circular(kRadiusControl));

      await tester.tap(find.byKey(const ValueKey('auto_record_banner_action')));
      await tester.pumpAndSettle();

      // 默认导航到引导页（可看到四步内容）
      expect(find.text('自动记账健康'), findsOneWidget);
      expect(find.text('通知使用权'), findsOneWidget);
      expect(find.text('电池优化白名单'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('健康（已开启 + 最近有捕获）→ 不显示横幅；电池未加白名单也不打扰', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(
          batteryIgnored: false,
          lastEventAt: _now.subtract(const Duration(hours: 3)),
        ),
      );
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();

      expect(find.byKey(_bannerKey), findsNothing);
      expect(find.text('自动记账未开启'), findsNothing);
    });

    testWidgets('超过 24 小时无捕获 → 显示横幅，点「查看保活设置」进入引导页', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(lastEventAt: _now.subtract(const Duration(hours: 25))),
      );
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();

      expect(find.byKey(_bannerKey), findsOneWidget);
      expect(find.text('自动记账已开启，近期暂无新捕获'), findsOneWidget);
      expect(find.textContaining('不等于掉线'), findsOneWidget);
      expect(find.text('查看保活设置'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('auto_record_banner_action')));
      await tester.pumpAndSettle();
      expect(find.text('自动记账健康'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('guide_step_autostart')),
        findsOneWidget,
      );
    });

    testWidgets('已开启但尚未捕获 → 显示等待第一条支付通知的提示', (tester) async {
      final service = _FakeCaptureHealthService(_health(lastEventAt: null));
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();

      expect(find.byKey(_bannerKey), findsOneWidget);
      expect(find.text('自动记账已开启，等待第一条支付通知'), findsOneWidget);
      expect(find.text('去验证'), findsOneWidget);
    });

    testWidgets('原生不可用 / fetch 抛异常 → 不显示横幅、不崩溃', (tester) async {
      final service = _FakeCaptureHealthService(CaptureHealth.unavailable());
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsNothing);
      expect(tester.takeException(), isNull);

      final throwing = _FakeCaptureHealthService(_health())
        ..throwOnFetch = true;
      await tester.pumpWidget(
        _bannerHost(throwing, store: _FakeBannerStore(null)).copyWithKey(),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点关闭 → 横幅消失并记住签名；原因变化后重新出现', (tester) async {
      final store = _FakeBannerStore(null);
      final service = _FakeCaptureHealthService(
        _health(notificationAccess: false, lastEventAt: null),
      );
      await tester.pumpWidget(_bannerHost(service, store: store));
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('auto_record_banner_dismiss')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsNothing);
      expect(store.value, 'notificationOff');
      expect(store.writes, 1);

      // 重新进入（新的 State 读取同一存储）仍然隐藏。
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      await tester.pumpWidget(_bannerHost(service, store: store));
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsNothing);

      // 用户之后开启了通知：原因变成 stale → 新原因重新提示。
      service.health = _health(
        lastEventAt: _now.subtract(const Duration(hours: 30)),
      );
      await _backgroundAndResume(tester);
      expect(find.byKey(_bannerKey), findsOneWidget);
      expect(find.text('自动记账已开启，近期暂无新捕获'), findsOneWidget);
    });

    testWidgets('回前台自动刷新：开启通知后横幅自动消失', (tester) async {
      final service = _FakeCaptureHealthService(
        _health(notificationAccess: false, lastEventAt: null),
      );
      await tester.pumpWidget(_bannerHost(service));
      await tester.pumpAndSettle();
      expect(find.byKey(_bannerKey), findsOneWidget);
      expect(service.fetchCount, 1);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(service.fetchCount, 1);

      service.health = _health(
        lastEventAt: _now.subtract(const Duration(minutes: 1)),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(service.fetchCount, 2);
      expect(find.byKey(_bannerKey), findsNothing);
    });
  });

  group('AutoRecordBannerStore（SharedPreferences）', () {
    test('读写关闭签名', () async {
      SharedPreferences.setMockInitialValues({});
      const store = AutoRecordBannerStore();
      expect(await store.readDismissed(), isNull);
      await store.writeDismissed('stale');
      expect(await store.readDismissed(), 'stale');
    });
  });
}

extension on Widget {
  /// 换一个不同的 key 强制重建 Banner 的 State（模拟退出后重新进入页面）。
  Widget copyWithKey() => KeyedSubtree(key: UniqueKey(), child: this);
}
