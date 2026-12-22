// LifeOS v2.1 · 连接/账号页与诊断页交互测试（P0-A §3.2.1 / P0-B 手动诊断）。
//
// 覆盖：
//  1) 「测试连接（不保存）」只读探测：失败显示失败类型与排查提示，不改任何配置/状态；
//  2) 「保存并测试连接」在地址探测失败时直接停止，不改任何配置；
//  3) 「切换账号」弹窗显示待同步摘要，确认后退出：清 Key、保留旧分区（旧 key 封存而非删除）；
//  4) 诊断页：地址测速、最近请求指标（最新在前 + 清空）、同步开关（可关 + 全部恢复默认）、
//     账号数据分区与封存数据恢复。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/settings/connection_and_account_page.dart';
import 'package:lifeos_app/pages/settings/version_sync_diagnostics_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/api_metrics.dart';
import 'package:lifeos_app/services/api_request_policy.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/sync_toggles.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    220,
    scrollable: find.byType(Scrollable).first,
    maxScrolls: 60,
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('连接页：测试连接（不保存）失败显示失败类型与提示，且不改配置/状态', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'http://127.0.0.1:9',
      'api_key': 'key-a',
    });
    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:9'
      ..apiKey = 'key-a';
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(home: ConnectionAndAccountPage(state: state)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('profile_v18_server_url_field')),
      'not a url',
    );
    final probeBtn = find.byKey(const ValueKey('profile_v21_probe_button'));
    await tester.ensureVisible(probeBtn);
    await tester.tap(probeBtn);
    await tester.pumpAndSettle();

    expect(find.textContaining('连接失败（invalid_url）'), findsOneWidget);
    expect(find.textContaining('请检查地址格式'), findsOneWidget);
    // 不保存、不带 Key、不改任何配置/状态。
    expect(state.serverUrl, 'http://127.0.0.1:9');
    expect(state.apiKey, 'key-a');
    expect(state.currentMember, isNull);
    expect(state.accountScopeKey, '');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('server_url'), 'http://127.0.0.1:9');
    expect(prefs.getString('api_key'), 'key-a');
  });

  testWidgets('连接页：保存并测试在地址探测失败时直接停止，不改任何配置', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'http://127.0.0.1:9',
      'api_key': 'key-a',
    });
    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:9'
      ..apiKey = 'key-a';
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(home: ConnectionAndAccountPage(state: state)),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey('profile_v18_server_url_field')),
      'ftp://bad',
    );
    await tester.enterText(
      find.byKey(const ValueKey('profile_v18_api_key_field')),
      'new-key',
    );
    final saveBtn = find.byKey(const ValueKey('profile_v18_save_and_test'));
    await tester.ensureVisible(saveBtn);
    await tester.tap(saveBtn);
    await tester.pumpAndSettle();

    expect(find.textContaining('连接失败（invalid_url）'), findsOneWidget);
    expect(state.serverUrl, 'http://127.0.0.1:9');
    expect(state.apiKey, 'key-a');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('server_url'), 'http://127.0.0.1:9');
    expect(prefs.getString('api_key'), 'key-a');
  });

  testWidgets('连接页：切换账号弹窗显示待同步摘要，确认后清 Key 并保留旧分区', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'http://127.0.0.1:9',
      'api_key': 'key-a',
      'outbox_v1': jsonEncode([
        {
          'op': 'upsert',
          'resource': 'todos',
          'id': 'p1',
          'payload': {'id': 'p1', 'title': '待发'},
          'status': 'pending',
        },
      ]),
    });
    final prefs = await SharedPreferences.getInstance();
    final state = AppState()
      ..serverUrl = 'http://127.0.0.1:9'
      ..apiKey = 'key-a'
      ..currentMember = {'id': 'u1', 'name': '小明', 'role': 'member'};
    addTearDown(state.dispose);
    state.outbox.attach(prefs);
    expect(state.outbox.pendingCount, 1);

    await tester.pumpWidget(
      MaterialApp(home: ConnectionAndAccountPage(state: state)),
    );
    await tester.pumpAndSettle();

    final switchBtn = find.byKey(const ValueKey('profile_v18_switch_account'));
    await tester.ensureVisible(switchBtn);
    await tester.tap(switchBtn);
    await tester.pumpAndSettle();
    expect(find.text('切换账号？'), findsOneWidget);
    expect(find.textContaining('待发送 1 条'), findsWidgets);
    expect(find.textContaining('保留在本机旧账号分区'), findsWidgets);

    await tester.tap(find.widgetWithText(FilledButton, '确认切换'));
    await tester.pumpAndSettle();
    // 退出流程里会等待平台通道（NativeBridge.setReminders）返回，widget 测试需放行真实异步。
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();

    expect(state.apiKey, '');
    expect(state.accountScopeKey, '');
    expect(state.currentMember, isNull);
    expect(state.outbox.entries, isEmpty);
    expect(state.outbox.isBoundEmpty, isTrue);
    final keyField = tester.widget<TextField>(
      find.byKey(const ValueKey('profile_v18_api_key_field')),
    );
    expect(keyField.controller?.text, isEmpty);
    expect(find.textContaining('已退出当前账号'), findsWidgets);
    // 旧版未分区 outbox 被封存（可恢复），而不是被删除。
    expect(prefs.containsKey('outbox_v1'), isFalse);
    expect(
      AccountScope.sealedIndex(prefs).map((e) => e['original']),
      contains('outbox_v1'),
    );
  });

  testWidgets('诊断页：地址测速、请求指标清空、同步开关与账号分区/封存恢复', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'server_url': 'http://127.0.0.1:9',
      'api_key': 'key-a',
      'cache_todos': '[{"id":"legacy"}]',
    });
    final prefs = await SharedPreferences.getInstance();
    await AccountScope.sealLegacyKeys(
      prefs,
      baseKeys: <String>['cache_todos'],
      reason: 'account_switch',
    );
    await SyncToggles.instance.load(prefs);
    for (final k in SyncToggleKeys.all) {
      await SyncToggles.instance.set(k, true);
    }
    ApiMetrics.instance.clear();
    ApiMetrics.instance.record(
      const ApiMetricEntry(
        requestId: 'r1',
        method: 'GET',
        pathTemplate: '/api/me',
        kind: ApiRequestKind.read,
        attempts: 1,
        statusCode: 200,
        requestBytes: 0,
        responseBytes: 42,
        durationMs: 12,
        outcome: 'ok',
      ),
    );
    addTearDown(() async {
      ApiMetrics.instance.clear();
      for (final k in SyncToggleKeys.all) {
        await SyncToggles.instance.set(k, true);
      }
    });

    final state = AppState()
      ..serverUrl = 'not a url'
      ..apiKey = 'key-a';
    addTearDown(state.dispose);
    await tester.pumpWidget(
      MaterialApp(home: VersionSyncDiagnosticsPage(state: state)),
    );
    await tester.pumpAndSettle();

    // 地址测速：invalid_url 立即失败并显示失败类型/原因。
    final probeBtn = find.byKey(const ValueKey('diagnostics_v21_probe_button'));
    await _reveal(tester, probeBtn);
    await tester.tap(probeBtn);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('diagnostics_v21_probe_result')),
      findsOneWidget,
    );
    expect(find.textContaining('连接失败（invalid_url）'), findsOneWidget);

    // 最近请求指标：最新在前，清空后显示空提示。
    final metricLine = find.textContaining('#1 GET /api/me [read] 200 ok 12ms');
    await _reveal(tester, metricLine);
    expect(metricLine, findsOneWidget);
    final clearBtn = find.byKey(const ValueKey('diagnostics_v21_metrics_clear'));
    await _reveal(tester, clearBtn);
    await tester.tap(clearBtn);
    await tester.pumpAndSettle();
    expect(find.textContaining('暂无请求记录'), findsOneWidget);
    expect(ApiMetrics.instance.recent(), isEmpty);

    // 同步开关：可单独关闭，且「全部恢复默认」重新打开。
    final toggleKey =
        'diagnostics_v21_toggle_${SyncToggleKeys.networkPolicy}';
    final toggle = find.byKey(ValueKey(toggleKey));
    await _reveal(tester, toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(SyncToggles.instance.valueOf(SyncToggleKeys.networkPolicy), isFalse);
    final resetBtn = find.byKey(const ValueKey('diagnostics_v21_toggle_reset'));
    await _reveal(tester, resetBtn);
    await tester.tap(resetBtn);
    await tester.pumpAndSettle();
    for (final k in SyncToggleKeys.all) {
      expect(SyncToggles.instance.valueOf(k), isTrue, reason: '恢复默认：$k');
    }

    // 账号数据分区：未确认 + 封存 1 项；恢复封存数据后写回原 key。
    final restoreBtn = find.byKey(
      const ValueKey('diagnostics_v21_restore_sealed'),
    );
    await _reveal(tester, restoreBtn);
    expect(find.text('账号数据分区'), findsOneWidget);
    expect(find.text('未确认'), findsOneWidget);
    expect(find.textContaining('封存旧数据'), findsOneWidget);
    expect(find.text('1 项'), findsOneWidget);
    await tester.tap(restoreBtn);
    await tester.pumpAndSettle();
    expect(find.text('恢复封存的旧数据？'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '确认恢复'));
    await tester.pumpAndSettle();
    expect(prefs.getString('cache_todos'), '[{"id":"legacy"}]');
    expect(AccountScope.sealedIndex(prefs), isEmpty);
    expect(find.text('0 项'), findsOneWidget);
  });
}
