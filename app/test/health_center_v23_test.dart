// v2.3 §13.3：家庭健康中心（客户端）测试。
//
// 覆盖：
//  - evaluateHealth 纯函数（积压阈值 30 分钟 warn / 2 小时或失败 error；备份未知与失败分开；
//    同步失败、版本不一致、权限未知/关闭、异常记录）；
//  - 健康中心页渲染（每项严重度/影响/上次成功/动作）、管理员汇总、入口与跳转；
//  - ProfilePage 入口与设置搜索条目。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/settings/feedback_page.dart';
import 'package:lifeos_app/pages/settings/health_center_page.dart';
import 'package:lifeos_app/pages/settings/settings_search_page.dart';
import 'package:lifeos_app/pages/settings/version_sync_diagnostics_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/backup_models.dart';
import 'package:lifeos_app/services/error_log_store.dart';
import 'package:lifeos_app/services/health_center.dart';
import 'package:lifeos_app/services/operation_trace.dart';
import 'package:lifeos_app/utils/app_version.dart';
import 'package:shared_preferences/shared_preferences.dart';

final DateTime _now = DateTime(2026, 12, 21, 12, 0, 0);

HealthInput _okInput({
  bool configured = true,
  bool syncing = false,
  DateTime? lastSyncedAt,
  List<String> failedResources = const <String>[],
  String? lastError,
  int pendingOutboxCount = 0,
  int failedOutboxCount = 0,
  int chatPendingCount = 0,
  int chatFailedCount = 0,
  int? oldestOutboxWaitMs,
  int? oldestChatWaitMs,
  int pendingPaymentReviews = 0,
  int pendingTransactions = 0,
  int localBackupCount = 1,
  DateTime? latestBackupAt,
  bool? latestBackupValid = true,
  // 固定版本样本：不随构建版本变化，专门覆盖「一致 / 不一致」判定。
  String appVersion = '2.2.0',
  String? serverVersion = '2.2.0',
  bool? notificationPermission = true,
  bool? usagePermission = true,
  int recentErrorCount = 0,
  bool scopeConfirmed = true,
  bool neverSynced = false,
  int transactionCount = 3,
  int messageCount = 2,
  int tripCount = 1,
  int localDeltaErrorCount = 0,
}) {
  return HealthInput(
    configured: configured,
    syncing: syncing,
    lastSyncedAt: neverSynced
        ? null
        : (lastSyncedAt ?? _now.subtract(const Duration(minutes: 5))),
    failedResources: failedResources,
    lastError: lastError,
    pendingOutboxCount: pendingOutboxCount,
    failedOutboxCount: failedOutboxCount,
    chatPendingCount: chatPendingCount,
    chatFailedCount: chatFailedCount,
    oldestOutboxWaitMs: oldestOutboxWaitMs,
    oldestChatWaitMs: oldestChatWaitMs,
    pendingPaymentReviews: pendingPaymentReviews,
    pendingTransactions: pendingTransactions,
    localBackupCount: localBackupCount,
    latestBackupAt:
        latestBackupAt ?? _now.subtract(const Duration(days: 1)),
    latestBackupValid: latestBackupValid,
    appVersion: appVersion,
    serverVersion: serverVersion,
    notificationPermission: notificationPermission,
    usagePermission: usagePermission,
    recentErrorCount: recentErrorCount,
    scopeConfirmed: scopeConfirmed,
    transactionCount: transactionCount,
    messageCount: messageCount,
    tripCount: tripCount,
    localDeltaErrorCount: localDeltaErrorCount,
  );
}

LocalBackupFileInfo _backup({
  required bool valid,
  DateTime? modifiedAt,
}) {
  return LocalBackupFileInfo(
    path: '/tmp/lifeos_local_backup_test.json',
    fileName: 'lifeos_local_backup_test.json',
    sizeBytes: 1024,
    modifiedAt: modifiedAt ?? _now.subtract(const Duration(days: 1)),
    valid: valid,
    error: valid ? null : '校验失败',
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    ErrorLogStore.instance.resetForTest();
    OperationTraceStore.instance.resetForTest();
  });

  group('evaluateHealth（纯函数）', () {
    test('全部正常：8 项且总体 ok', () {
      final report = evaluateHealth(_okInput(), now: _now);
      expect(
        report.items.map((e) => e.id).toList(),
        ['server', 'sync', 'queues', 'backup', 'local_data', 'permissions', 'version', 'errors'],
      );
      expect(report.overall, HealthSeverity.ok);
      expect(report.attentionCount, 0);
      expect(report.overallLabel, '系统状态正常');
      final backup = report.byId('backup')!;
      expect(backup.severity, HealthSeverity.ok);
      expect(backup.detail, contains('校验通过'));
      expect(backup.detail, contains('服务端备份状态未知'));
      expect(backup.lastSuccessLabel, contains('上次成功'));
    });

    test('版本固定样本：一致为 ok、不一致为 warn，不依赖当前构建版本', () {
      final same = evaluateHealth(
        _okInput(appVersion: '2.2.0', serverVersion: '2.2.0'),
        now: _now,
      ).byId('version')!;
      expect(same.severity, HealthSeverity.ok);
      expect(same.detail, 'App v2.2.0 · 服务端 v2.2.0（一致）');

      final mismatch = evaluateHealth(
        _okInput(appVersion: '2.2.0', serverVersion: '2.1.0'),
        now: _now,
      ).byId('version')!;
      expect(mismatch.severity, HealthSeverity.warn);
      expect(mismatch.detail, contains('App v2.2.0'));
      expect(mismatch.detail, contains('服务端 v2.1.0'));
      expect(mismatch.detail, contains('不一致'));
      expect(mismatch.detail, isNot(contains('（一致）')));
    });

    test('未配置服务器：连接 warn、同步 unknown；provider 跳转动作存在', () {
      final report = evaluateHealth(
        _okInput(
          configured: false,
          neverSynced: true,
          serverVersion: null,
          notificationPermission: null,
          usagePermission: null,
          localBackupCount: 0,
          latestBackupValid: null,
          scopeConfirmed: false,
          recentErrorCount: 0,
        ),
        now: _now,
      );
      expect(report.byId('server')!.severity, HealthSeverity.warn);
      expect(report.byId('server')!.actions, contains(HealthActions.openConnection));
      expect(report.byId('sync')!.severity, HealthSeverity.unknown);
      expect(report.byId('permissions')!.severity, HealthSeverity.unknown);
      expect(report.byId('version')!.severity, HealthSeverity.unknown);
    });

    test('积压阈值：10 分钟 ok，45 分钟 warn，3 小时 error；任何失败直接 error', () {
      HealthItem queues(HealthInput input) =>
          evaluateHealth(input, now: _now).byId('queues')!;

      expect(
        queues(_okInput(pendingOutboxCount: 1, oldestOutboxWaitMs: 10 * 60 * 1000))
            .severity,
        HealthSeverity.ok,
      );
      final warn = queues(
        _okInput(pendingOutboxCount: 2, oldestOutboxWaitMs: 45 * 60 * 1000),
      );
      expect(warn.severity, HealthSeverity.warn);
      expect(warn.detail, contains('超过 30 分钟'));

      final err = queues(
        _okInput(pendingOutboxCount: 3, oldestOutboxWaitMs: 3 * 3600 * 1000),
      );
      expect(err.severity, HealthSeverity.error);
      expect(err.detail, contains('超过 2 小时'));

      // 聊天队列积压同样计入阈值。
      expect(
        queues(
          _okInput(chatPendingCount: 1, oldestChatWaitMs: 40 * 60 * 1000),
        ).severity,
        HealthSeverity.warn,
      );
      expect(
        queues(
          _okInput(chatPendingCount: 1, oldestChatWaitMs: 3 * 3600 * 1000),
        ).severity,
        HealthSeverity.error,
      );

      // 任何失败直接升级，且提供仅重试失败项动作。
      final failed = queues(_okInput(failedOutboxCount: 1));
      expect(failed.severity, HealthSeverity.error);
      expect(failed.actions, contains(HealthActions.retryFailed));
      expect(
        queues(_okInput(chatFailedCount: 1, oldestChatWaitMs: 1000)).severity,
        HealthSeverity.error,
      );
      // 待核对通知/交易只做提示，不升级。
      final reviews = queues(
        _okInput(pendingPaymentReviews: 1, pendingTransactions: 2),
      );
      expect(reviews.severity, HealthSeverity.ok);
      expect(reviews.detail, contains('待核对通知 1 条'));
      expect(reviews.detail, contains('待核对交易 2 笔'));
    });

    test('备份状态：未知（无备份）与失败（校验失败）分开；过期 warn', () {
      final unknown = evaluateHealth(
        _okInput(localBackupCount: 0, latestBackupValid: null),
        now: _now,
      ).byId('backup')!;
      expect(unknown.severity, HealthSeverity.unknown);
      expect(unknown.detail, contains('备份状态未知'));
      expect(unknown.detail, isNot(contains('校验失败')));
      expect(unknown.lastSuccessLabel, '暂无本机备份');

      final failed = evaluateHealth(
        _okInput(localBackupCount: 2, latestBackupValid: false),
        now: _now,
      ).byId('backup')!;
      expect(failed.severity, HealthSeverity.error);
      expect(failed.detail, contains('校验失败'));

      final stale = evaluateHealth(
        _okInput(
          latestBackupValid: true,
          latestBackupAt: _now.subtract(const Duration(days: 10)),
        ),
        now: _now,
      ).byId('backup')!;
      expect(stale.severity, HealthSeverity.warn);
      expect(stale.detail, contains('超过 7 天'));

      final ok = evaluateHealth(_okInput(), now: _now).byId('backup')!;
      expect(ok.severity, HealthSeverity.ok);
      expect(ok.actions, contains(HealthActions.openBackup));
    });

    test('同步失败：error + 失败资源明细 + 仅重试失败项；附属步骤未完成 warn', () {
      final report = evaluateHealth(
        _okInput(failedResources: ['goals', 'todos']),
        now: _now,
      );
      final sync = report.byId('sync')!;
      expect(sync.severity, HealthSeverity.error);
      expect(sync.detail, contains('2 项资源同步失败'));
      expect(sync.detail, contains('goals'));
      expect(sync.detail, contains('todos'));
      expect(sync.actions, contains(HealthActions.retryFailed));
      expect(sync.actions, contains(HealthActions.openDiagnostics));
      expect(report.overall, HealthSeverity.error);

      final partial = evaluateHealth(
        _okInput(lastError: '同步未完成：简报失败'),
        now: _now,
      ).byId('sync')!;
      expect(partial.severity, HealthSeverity.warn);

      final syncing = evaluateHealth(_okInput(syncing: true), now: _now)
          .byId('sync')!;
      expect(syncing.severity, HealthSeverity.ok);
      expect(syncing.detail, contains('正在同步'));
    });

    test('版本与权限：不一致 warn、权限未知 unknown/关闭 warn、异常记录 warn', () {
      final mismatch = evaluateHealth(
        _okInput(appVersion: '2.2.0', serverVersion: '2.1.0'),
        now: _now,
      ).byId('version')!;
      expect(mismatch.severity, HealthSeverity.warn);
      expect(mismatch.detail, contains('不一致'));

      final vUnknown = evaluateHealth(
        _okInput(serverVersion: null),
        now: _now,
      ).byId('version')!;
      expect(vUnknown.severity, HealthSeverity.unknown);

      final permUnknown = evaluateHealth(
        _okInput(notificationPermission: null, usagePermission: null),
        now: _now,
      ).byId('permissions')!;
      expect(permUnknown.severity, HealthSeverity.unknown);
      expect(
        permUnknown.actions,
        contains(HealthActions.openNotificationSettings),
      );

      final permOff = evaluateHealth(
        _okInput(notificationPermission: false),
        now: _now,
      ).byId('permissions')!;
      expect(permOff.severity, HealthSeverity.warn);
      expect(permOff.detail, contains('通知权限未开启'));

      final errors = evaluateHealth(
        _okInput(recentErrorCount: 2),
        now: _now,
      ).byId('errors')!;
      expect(errors.severity, HealthSeverity.warn);
      expect(errors.detail, contains('2 条'));
      expect(errors.actions, contains(HealthActions.feedbackError));

      // 本地增量写入回退 → 本地数据 warn。
      final local = evaluateHealth(
        _okInput(localDeltaErrorCount: 1),
        now: _now,
      ).byId('local_data')!;
      expect(local.severity, HealthSeverity.warn);
      expect(local.detail, contains('本地缓存：账本 3 · 消息 2 · 足迹 1'));
    });
  });

  group('healthInputFromState', () {
    test('从 AppState 组装输入：失败资源/队列/备份/计数/错误数', () async {
      final s = AppState()
        ..serverUrl = 'http://127.0.0.1:9'
        ..apiKey = 'k'
        ..accountScopeKey = 'scope';
      addTearDown(s.dispose);
      s.syncErrors['goals'] = 'HTTP 503';
      s.pendingOutboxCount; // getter no-op
      await s.outbox.enqueueUpsert('todos', 'l1', {'id': 'l1'});
      final input = healthInputFromState(
        s,
        backups: [_backup(valid: true), _backup(valid: false)],
        notificationPermission: true,
        usagePermission: null,
        serverVersion: '2.2.0',
        recentErrorCount: 1,
      );
      expect(input.configured, isTrue);
      expect(input.failedResources, ['goals']);
      expect(input.pendingOutboxCount, 1);
      expect(input.failedOutboxCount, 0);
      expect(input.localBackupCount, 2);
      expect(input.latestBackupValid, isTrue, reason: '取最近（modifiedAt 最新）的备份');
      expect(input.notificationPermission, isTrue);
      expect(input.usagePermission, isNull);
      expect(input.recentErrorCount, 1);
      expect(input.scopeConfirmed, isTrue);
      expect(input.oldestOutboxWaitMs, isNotNull);
      expect(input.appVersion, kAppVersion, reason: '客户端版本取当次构建版本');
      expect(input.serverVersion, '2.2.0', reason: '服务端版本来自探测结果');
    });

    test('当前构建版本 vs 固定的旧服务端版本：组装后仍判为不一致', () {
      final s = AppState();
      addTearDown(s.dispose);
      final input = healthInputFromState(s, serverVersion: '2.1.0');
      expect(input.appVersion, kAppVersion);
      final version = evaluateHealth(input, now: _now).byId('version')!;
      expect(version.severity, HealthSeverity.warn);
      expect(version.detail, contains('App v${normalizeVersion(kAppVersion)}'));
      expect(version.detail, contains('服务端 v2.1.0'));
      expect(version.detail, contains('不一致'));
    });
  });

  group('健康中心页（Widget）', () {
    testWidgets('成员视图：渲染严重度/影响/上次成功，备份未知，跳转反馈与诊断', (tester) async {
      tester.view.physicalSize = const Size(500, 3600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState()
        ..apiKey = ''
        ..currentMember = {'id': 'm1', 'name': '小明', 'role': 'member'};
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: HealthCenterPage(
            state: state,
            backupLoader: () async => const <LocalBackupFileInfo>[],
            notificationPermissionLoader: () async => null,
            usagePermissionLoader: () async => null,
            now: _now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('系统健康与数据体检'), findsOneWidget);
      expect(find.byKey(const ValueKey('health_v23_overall')), findsOneWidget);
      for (final id in const [
        'server',
        'sync',
        'queues',
        'backup',
        'local_data',
        'permissions',
        'version',
        'errors',
      ]) {
        expect(
          find.byKey(ValueKey('health_v23_item_$id')),
          findsOneWidget,
          reason: '缺少健康项 $id',
        );
        expect(
          find.byKey(ValueKey('health_v23_item_${id}_last_success')),
          findsOneWidget,
        );
      }
      // 未配置服务器 → 连接项「留意」；备份未知（不是失败）。
      final serverSev = tester.widget<Text>(
        find.byKey(const ValueKey('health_v23_item_server_severity')),
      );
      expect(serverSev.data, '留意');
      final backupSev = tester.widget<Text>(
        find.byKey(const ValueKey('health_v23_item_backup_severity')),
      );
      expect(backupSev.data, '未知');
      expect(find.textContaining('影响：'), findsWidgets);
      // 版本项详情读取当次构建版本；未探测时服务端版本为未知。
      expect(
        find.textContaining(
          'App v${normalizeVersion(kAppVersion)}；服务端版本未知（未探测）',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('health_v23_admin_summary')), findsNothing);

      // 头部按钮：立即同步 / 仅重试失败项 / 导出本机备份 / 导入与同步 / 反馈报障。
      for (final key in const [
        'health_v23_sync_now',
        'health_v23_retry_failed',
        'health_v23_export_backup',
        'health_v23_import_sync',
        'health_v23_feedback',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '缺少按钮 $key');
      }

      // 反馈报障 → 反馈页。
      await tester.tap(find.byKey(const ValueKey('health_v23_feedback')));
      await tester.pumpAndSettle();
      expect(find.byType(FeedbackPage), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // 「更多」里的同步诊断入口。
      final diagEntry = find.byKey(const ValueKey('health_v23_open_diagnostics'));
      await tester.scrollUntilVisible(
        diagEntry,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(diagEntry);
      await tester.pumpAndSettle();
      expect(find.byType(VersionSyncDiagnosticsPage), findsOneWidget);
    });

    testWidgets('失败资源与队列升级：同步项 error + 仅重试失败项可用；管理员汇总可见', (tester) async {
      tester.view.physicalSize = const Size(500, 3600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState()
        ..serverUrl = 'http://127.0.0.1:9'
        ..apiKey = 'k'
        ..currentMember = {'id': 'm-admin', 'name': '管理员', 'role': 'admin'};
      addTearDown(state.dispose);
      state.syncErrors['goals'] = 'HTTP 503';
      state.lastSyncedAt = _now.subtract(const Duration(minutes: 5));
      await state.outbox.enqueueUpsert('todos', 'l1', {'id': 'l1'});

      await tester.pumpWidget(
        MaterialApp(
          home: HealthCenterPage(
            state: state,
            backupLoader: () async => [
              _backup(valid: true),
            ],
            notificationPermissionLoader: () async => true,
            usagePermissionLoader: () async => true,
            now: _now,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final syncSev = tester.widget<Text>(
        find.byKey(const ValueKey('health_v23_item_sync_severity')),
      );
      expect(syncSev.data, '异常');
      expect(find.textContaining('goals'), findsWidgets);
      final retryBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('health_v23_retry_failed')),
      );
      expect(retryBtn.onPressed, isNotNull);
      final backupSev = tester.widget<Text>(
        find.byKey(const ValueKey('health_v23_item_backup_severity')),
      );
      expect(backupSev.data, '正常');

      // 管理员汇总（本机已知）+ 服务端诊断未接入说明。
      final adminCard = find.byKey(const ValueKey('health_v23_admin_summary'));
      await tester.scrollUntilVisible(
        adminCard,
        250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(adminCard, findsOneWidget);
      expect(find.text('管理员汇总（本机已知）'), findsOneWidget);
      expect(find.textContaining('慢接口 Top3'), findsOneWidget);
      expect(find.textContaining('服务端管理员诊断'), findsWidgets);
      // 管理员摘要展示当次构建版本（含构建号），不写死历史版本号。
      final expectedApp =
          'App v${normalizeVersion(kAppVersion)}（$kAppBuildTag）';
      expect(find.textContaining(expectedApp), findsWidgets);
    });
  });

  group('入口：Profile 与设置搜索', () {
    testWidgets('ProfilePage 顶栏「系统健康」入口进入健康中心（健康入口不新增卡片/行）', (tester) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final state = AppState()
        ..apiKey = ''
        ..currentMember = {'id': 'm1', 'name': '阿澈', 'role': 'member'};
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('profile_v23_health_entry')), findsOneWidget);
      // v2.3 H2 新增独立的「个人工具」入口卡；系统健康仍只在顶栏，
      // 没有为自己新增卡片/行；后续家庭协作规划卡为独立入口，不计入健康改动。
      expect(find.byKey(const ValueKey('profile_family_plan_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_personal_tools_entry')), findsOneWidget);
      expect(find.byType(Card), findsNWidgets(5));
      await tester.tap(find.byKey(const ValueKey('profile_v23_health_entry')));
      await tester.pumpAndSettle();
      expect(find.text('系统健康与数据体检'), findsOneWidget);
    });

    test('设置搜索包含「系统健康与数据体检」与「意见反馈与报障」并可被关键词命中', () {
      final state = AppState();
      addTearDown(state.dispose);
      final entries = buildSettingsSearchEntries(state);
      final health = entries.where((e) => e.matches('健康')).map((e) => e.title).toList();
      expect(health, contains('系统健康与数据体检'));
      final feedback = entries.where((e) => e.matches('反馈')).map((e) => e.title).toList();
      expect(feedback, contains('意见反馈与报障'));
      expect(
        entries.where((e) => e.matches('报障')).map((e) => e.title),
        containsAll(['系统健康与数据体检', '意见反馈与报障']),
      );
    });
  });

  group('版本与同步诊断页 v2.3 UI', () {
    testWidgets('失败资源横幅、仅重试失败项、分资源卡片与异常记录反馈预填', (tester) async {
      tester.view.physicalSize = const Size(500, 2400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues(<String, Object>{});
      ErrorLogStore.instance.resetForTest();
      final state = AppState();
      addTearDown(state.dispose);
      state.serverUrl = '';
      state.apiKey = '';
      state.syncErrors['goals'] = 'HTTP 503 (unavailable)';
      await tester.runAsync(() async {
        await ErrorLogStore.instance.capture(
          StateError('boom'),
          StackTrace.fromString('#0      A.b (package:lifeos_app/a.dart:2:3)'),
          source: 'flutter',
          page: '记账',
          now: DateTime(2026, 12, 21, 8),
        );
        await state.outbox.enqueueUpsert('todos', 'local-1', {'id': 'local-1'});
      });
      // 让待发资源有诊断（outbox 待发即合成 deferred 记录）。
      expect(state.resourceDiagnostics.containsKey('todos'), isTrue);

      await tester.pumpWidget(
        MaterialApp(home: VersionSyncDiagnosticsPage(state: state)),
      );
      await tester.pumpAndSettle();

      // 标题优先提示失败资源 + 失败横幅。
      final headline = tester.widget<Text>(
        find.byKey(const ValueKey('profile_v18_sync_headline')),
      );
      expect(headline.data, contains('1 项资源同步失败'));
      expect(headline.data, contains('goals'));
      expect(
        find.byKey(const ValueKey('diagnostics_v23_failed_banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('diagnostics_v23_retry_failed')),
        findsOneWidget,
      );
      // 原有按钮保留。
      expect(find.text('立即同步'), findsOneWidget);
      expect(find.text('重算目标/提醒'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('diagnostics_v23_feedback')),
        findsOneWidget,
      );

      // 数据体检卡片与分资源诊断卡片存在（todos 有待发条目的 deferred 记录）。
      expect(
        find.byKey(const ValueKey('diagnostics_v23_health_checks')),
        findsOneWidget,
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('diagnostics_v23_resource_todos')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.byKey(const ValueKey('diagnostics_v23_resource_todos')),
        findsOneWidget,
      );

      // 异常记录：从条目进入反馈页并预填异常类型与堆栈摘要。
      final errorFeedback = find.byKey(
        const ValueKey('diagnostics_v23_error_feedback_0'),
      );
      await tester.scrollUntilVisible(
        errorFeedback,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(errorFeedback);
      await tester.pumpAndSettle();
      expect(find.byType(FeedbackPage), findsOneWidget);
      final field = tester.widget<TextField>(
        find.byKey(const ValueKey('feedback_v23_text_field')),
      );
      expect(field.controller!.text, contains('异常类型：StateError'));
      expect(field.controller!.text, contains('a.dart:2:3'));
    });
  });
}
