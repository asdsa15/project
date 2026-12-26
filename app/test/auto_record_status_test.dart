import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/auto_record_guide_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/auto_record_status.dart';
import 'package:lifeos_app/services/capture_health.dart';
import 'package:lifeos_app/services/outbox.dart';
import 'package:shared_preferences/shared_preferences.dart';

final DateTime _now = DateTime(2026, 12, 20, 18, 0);

CaptureHealth _health({
  bool available = true,
  bool notificationAccess = true,
  bool? listenerConnected = true,
  DateTime? lastEventAt,
  DateTime? outageStartAt,
  DateTime? outageEndAt,
  bool outageAcked = true,
}) {
  return CaptureHealth(
    available: available,
    notificationAccess: notificationAccess,
    listenerConnected: listenerConnected,
    batteryOptimizationIgnored: true,
    batteryOptimizationSupported: true,
    lastEventAt: lastEventAt,
    outageStartAt: outageStartAt,
    outageEndAt: outageEndAt,
    outageAcked: outageAcked,
  );
}

AutoRecordStatusFact _fact(AutoRecordStatus status, String key) =>
    status.facts.firstWhere((f) => f.key == key);

class _FakeHealthService extends CaptureHealthService {
  _FakeHealthService(this.health);

  final CaptureHealth health;

  @override
  Future<CaptureHealth> fetch() async => health;
}

Widget _app({
  required CaptureHealthService service,
  AppState? state,
  DateTime? now,
  TextScaler? textScaler,
}) {
  return MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: textScaler ?? TextScaler.noScaling),
      child: child!,
    ),
    home: AutoRecordGuidePage(
      service: service,
      now: () => now ?? _now,
      state: state,
    ),
  );
}

void main() {
  group('projectAutoRecordStatus（纯投影）', () {
    test('四项事实的标签、顺序、key 固定', () {
      final status = projectAutoRecordStatus(
        health: _health(lastEventAt: _now.subtract(const Duration(minutes: 5))),
        now: _now,
      );

      expect(status.facts.map((f) => f.label).toList(), <String>[
        '通知权限',
        '最近捕获',
        '待上传',
        '最近成功同步',
      ]);
      expect(status.facts.map((f) => f.key).toList(), <String>[
        'notification_permission',
        'last_capture',
        'pending_upload',
        'last_sync',
      ]);
      expect(status.notificationPermission.value, '已开启');
      expect(status.notificationPermission.tone, AutoRecordFactTone.ok);
      expect(status.lastCapture.value, '5 分钟前');
      expect(status.lastCapture.detail, contains('接收支付通知正常'));
      expect(status.pendingUpload.value, '0 笔');
      expect(status.lastSync.value, '暂无记录');
      expect(status.explicitIssue, isNull);
    });

    test('已开启但超过 24 小时未捕获（长期没有消费）不算掉线或异常', () {
      final status = projectAutoRecordStatus(
        health: _health(
          lastEventAt: _now.subtract(const Duration(days: 30)),
          listenerConnected: true,
        ),
        now: _now,
      );

      final capture = _fact(status, 'last_capture');
      expect(capture.value, '30 天前');
      expect(capture.tone, AutoRecordFactTone.neutral);
      expect(capture.detail, contains('近期暂无新捕获（不等于掉线）'));
      expect(capture.detail, contains('2026-11-20 18:00'));
      expect(capture.detail, isNot(contains('可能被系统省电')));
      // 长时间没有消费只影响「最近捕获」的时间描述；
      // 权限仍为已开启、不产生显式故障、也不把状态标成告警色。
      expect(status.notificationPermission.value, '已开启');
      expect(status.notificationPermission.tone, AutoRecordFactTone.ok);
      expect(status.lastSync.tone, AutoRecordFactTone.neutral);
      expect(status.explicitIssue, isNull);
      expect(status.hasExplicitIssue, isFalse);
    });

    test('已开启但尚未捕获过：显示尚未捕获，不判掉线', () {
      final status = projectAutoRecordStatus(
        health: _health(lastEventAt: null, listenerConnected: true),
        now: _now,
      );

      expect(status.lastCapture.value, '尚未捕获');
      expect(status.lastCapture.tone, AutoRecordFactTone.neutral);
      expect(status.lastCapture.detail, contains('不等于掉线'));
      expect(status.explicitIssue, isNull);
    });

    test('只有明确的权限 / 引擎故障才产生异常说明', () {
      final permissionOff = projectAutoRecordStatus(
        health: _health(
          notificationAccess: false,
          lastEventAt: _now.subtract(const Duration(minutes: 5)),
        ),
        now: _now,
      );
      expect(permissionOff.notificationPermission.value, '未开启');
      expect(
        permissionOff.notificationPermission.tone,
        AutoRecordFactTone.warn,
      );
      expect(permissionOff.notificationPermission.detail, contains('通知使用权'));
      expect(permissionOff.explicitIssue, contains('通知权限未开启'));
      // 权限关闭与「最近捕获」是分开的事实：最近捕获仍如实显示，不被一并改成异常值。
      expect(permissionOff.lastCapture.value, '5 分钟前');
      expect(permissionOff.lastCapture.tone, AutoRecordFactTone.ok);

      final listenerOff = projectAutoRecordStatus(
        health: _health(
          listenerConnected: false,
          lastEventAt: _now.subtract(const Duration(minutes: 5)),
        ),
        now: _now,
      );
      expect(listenerOff.explicitIssue, contains('监听服务未连接'));

      final outage = projectAutoRecordStatus(
        health: _health(
          lastEventAt: _now.subtract(const Duration(hours: 3)),
          outageStartAt: _now.subtract(const Duration(hours: 6)),
          outageEndAt: _now.subtract(const Duration(hours: 4)),
          outageAcked: false,
        ),
        now: _now,
      );
      expect(outage.explicitIssue, contains('曾中断'));

      // 已核对的中断、旧版原生未上报 listenerConnected、正常在线都不算异常。
      final acked = projectAutoRecordStatus(
        health: _health(
          lastEventAt: _now.subtract(const Duration(days: 20)),
          outageStartAt: _now.subtract(const Duration(hours: 6)),
          outageEndAt: _now.subtract(const Duration(hours: 4)),
          outageAcked: true,
        ),
        now: _now,
      );
      expect(acked.explicitIssue, isNull);
      final legacy = projectAutoRecordStatus(
        health: _health(listenerConnected: null, lastEventAt: null),
        now: _now,
      );
      expect(legacy.explicitIssue, isNull);
    });

    test('原生不可用（非 Android / 通道异常）不误报未开启或掉线', () {
      for (final health in <CaptureHealth?>[
        null,
        CaptureHealth.unavailable(),
      ]) {
        final status = projectAutoRecordStatus(health: health, now: _now);
        expect(status.facts, hasLength(4));
        expect(status.notificationPermission.value, '无法读取');
        expect(status.notificationPermission.tone, AutoRecordFactTone.neutral);
        expect(status.lastCapture.value, '无法读取');
        expect(status.lastCapture.tone, AutoRecordFactTone.neutral);
        expect(
          status.facts.map((f) => f.value).toList(),
          isNot(contains('未开启')),
        );
        expect(status.explicitIssue, isNull);
      }
    });

    test('待上传只统计离线写队列 pending + failed，并给出拆分', () {
      final mixed = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        pendingOutboxCount: 2,
        failedOutboxCount: 1,
      );
      expect(mixed.pendingUpload.value, '3 笔');
      expect(mixed.pendingUpload.detail, contains('待上传 2 笔，失败待重试 1 笔'));
      expect(mixed.pendingUpload.detail, contains('仅统计离线写队列'));
      expect(mixed.pendingUpload.detail, contains('不含本机待核验账单'));
      expect(mixed.pendingUpload.tone, AutoRecordFactTone.warn);

      final pendingOnly = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        pendingOutboxCount: 2,
      );
      expect(pendingOnly.pendingUpload.value, '2 笔');
      expect(pendingOnly.pendingUpload.tone, AutoRecordFactTone.neutral);
      expect(pendingOnly.pendingUpload.detail, contains('待上传 2 笔，失败待重试 0 笔'));

      final negative = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        pendingOutboxCount: -1,
        failedOutboxCount: -2,
      );
      expect(negative.pendingUpload.value, '0 笔');

      final noLocalState = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        pendingOutboxCount: 5,
        failedOutboxCount: 3,
        hasLocalState: false,
      );
      expect(noLocalState.pendingUpload.value, '暂不可用');
      expect(noLocalState.pendingUpload.detail, isNot(contains('待上传 ')));
    });

    test('最近成功同步：无记录显示暂无记录，有真实记录才显示时间', () {
      final none = projectAutoRecordStatus(health: _health(), now: _now);
      expect(none.lastSync.value, '暂无记录');
      expect(none.lastSync.tone, AutoRecordFactTone.neutral);
      expect(none.lastSync.detail, contains('还没有成功同步的记录'));

      final recorded = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        lastSyncedAt: _now.subtract(const Duration(minutes: 5)),
      );
      expect(recorded.lastSync.value, '5 分钟前');
      expect(recorded.lastSync.tone, AutoRecordFactTone.ok);
      expect(recorded.lastSync.detail, contains('2026-12-20 17:55'));

      // 重启回放场景：只有持久化的 lastSyncTime 字符串，也能还原真实时间。
      final persisted = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        lastSyncTime: '2026-12-20T17:55:00',
      );
      expect(persisted.lastSync.value, '5 分钟前');
      expect(persisted.lastSync.detail, contains('2026-12-20 17:55'));

      final invalid = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        lastSyncTime: 'not-a-time',
      );
      expect(invalid.lastSync.value, '暂无记录');

      // 本次运行的真实 lastSyncedAt 优先于旧的持久化字符串。
      final precedence = projectAutoRecordStatus(
        health: _health(),
        now: _now,
        lastSyncedAt: _now.subtract(const Duration(minutes: 2)),
        lastSyncTime: '2026-12-20T10:00:00',
      );
      expect(precedence.lastSync.value, '2 分钟前');
      expect(precedence.lastSync.detail, contains('2026-12-20 17:58'));
    });
  });

  group('AutoRecordGuidePage 记账状态速览（widget）', () {
    testWidgets('四项标签可见；尚未捕获时仍可点「补导账单」进入导入页', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = AppState();
      final service = _FakeHealthService(_health(lastEventAt: null));

      await tester.pumpWidget(_app(service: service, state: state));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('guide_status_overview')),
        findsOneWidget,
      );
      for (final label in <String>['通知权限', '最近捕获', '待上传', '最近成功同步']) {
        expect(find.text(label), findsOneWidget, reason: '缺少状态标签：$label');
      }
      expect(find.textContaining('不依赖 AI 服务'), findsOneWidget);

      Text valueOf(String key) => tester.widget<Text>(
        find.byKey(ValueKey('auto_record_status_${key}_value')),
      );
      expect(valueOf('notification_permission').data, '已开启');
      expect(valueOf('last_capture').data, '尚未捕获');
      expect(valueOf('pending_upload').data, '0 笔');
      expect(valueOf('last_sync').data, '暂无记录');
      // 近期没有捕获 / 有待核验记录都不等于异常。
      expect(
        find.byKey(const ValueKey('auto_record_status_issue')),
        findsNothing,
      );

      final importButton = find.byKey(
        const ValueKey('auto_record_import_bills_btn'),
      );
      expect(importButton, findsOneWidget);
      expect(find.text('补导账单'), findsOneWidget);
      await tester.ensureVisible(importButton);
      await tester.pumpAndSettle();
      await tester.tap(importButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('账单导入向导'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('待上传与最近成功同步来自 AppState.outbox / lastSyncedAt 的真实数据', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kOutboxPrefsKey: jsonEncode(<Map<String, Object>>[
          <String, Object>{
            'op': 'upsert',
            'resource': 'transactions',
            'id': 'a',
            'status': 'pending',
          },
          <String, Object>{
            'op': 'upsert',
            'resource': 'transactions',
            'id': 'b',
            'status': 'pending',
          },
          <String, Object>{
            'op': 'delete',
            'resource': 'transactions',
            'id': 'c',
            'status': 'failed',
          },
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      final state = AppState();
      state.outbox.attach(prefs);
      state.lastSyncedAt = _now.subtract(const Duration(minutes: 5));
      final service = _FakeHealthService(
        _health(lastEventAt: _now.subtract(const Duration(hours: 3))),
      );

      await tester.pumpWidget(_app(service: service, state: state));
      await tester.pumpAndSettle();

      Text valueOf(String key) => tester.widget<Text>(
        find.byKey(ValueKey('auto_record_status_${key}_value')),
      );
      Text detailOf(String key) => tester.widget<Text>(
        find.byKey(ValueKey('auto_record_status_${key}_detail')),
      );
      expect(valueOf('last_capture').data, '3 小时前');
      expect(valueOf('pending_upload').data, '3 笔');
      expect(detailOf('pending_upload').data, contains('待上传 2 笔，失败待重试 1 笔'));
      expect(valueOf('last_sync').data, '5 分钟前');
      expect(detailOf('last_sync').data, contains('2026-12-20 17:55'));
      expect(
        find.byKey(const ValueKey('auto_record_status_issue')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏 320 + 1.5 倍字号：状态卡片文字换行不溢出，补导按钮可见', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = AppState();
      state.lastSyncTime = '2026-12-20T17:55:00';
      final service = _FakeHealthService(
        _health(
          notificationAccess: false,
          lastEventAt: _now.subtract(const Duration(days: 30)),
        ),
      );

      await tester.pumpWidget(
        _app(
          service: service,
          state: state,
          textScaler: const TextScaler.linear(1.5),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final importButton = find.byKey(
        const ValueKey('auto_record_import_bills_btn'),
      );
      await tester.ensureVisible(importButton);
      await tester.pumpAndSettle();
      expect(importButton, findsOneWidget);
      expect(tester.takeException(), isNull);

      final scrollable = find.byType(SingleChildScrollView);
      await tester.drag(scrollable, const Offset(0, -600), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
