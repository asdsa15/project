// v1.6 §13.3 管理员提权 / 审计 / 诊断 UI 测试：
// 提权表单校验、二次校验失败、续期（再次校验）、结束并生成摘要、立即撤销、
// 到期自动清除；审计筛选与导出提示/导出成功；诊断快照渲染、旧服务端降级、AI 只读问答。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/admin/admin_audit_page.dart';
import 'package:lifeos_app/pages/admin/admin_diagnostics_page.dart';
import 'package:lifeos_app/pages/admin/admin_elevation_page.dart';
import 'package:lifeos_app/services/admin_ops_service.dart';
import 'package:lifeos_app/services/admin_service.dart' show AdminMember;
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeOps extends AdminOpsService {
  _FakeOps() : super(baseUrl: 'http://fake.local', apiKey: 'k');

  final List<Map<String, dynamic>> startCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> renewCalls = <Map<String, dynamic>>[];
  final List<String> revokeCalls = <String>[];
  final List<String> endCalls = <String>[];
  final List<Map<String, dynamic>> auditCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> exportCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> askCalls = <Map<String, dynamic>>[];
  int diagnosticsCalls = 0;

  String? failStartMessage;
  String? failRenewMessage;
  bool failDiagnostics = false;

  AdminAuditResult auditResult = const AdminAuditResult(entries: <AdminAuditEntry>[]);
  String exportContent = '# 审计导出\n- 记录 1：导出审计日志';
  AdminDiagnosticsSnapshot diagnostics = const AdminDiagnosticsSnapshot(
    available: true,
    source: 'health',
    status: 'ok',
    db: 'ok',
    version: '1.6.0',
    members: 4,
    uptimeMs: 7200000,
    dbSizeBytes: 1048576,
    uploadsSizeBytes: 2048,
    diskFreeBytes: 1024 * 1024 * 1024,
    diskTotalBytes: 4 * 1024 * 1024 * 1024,
    failedResources: <String>['goals'],
    errorCount: 2,
    paymentTotal: 10,
    paymentFailed: 1,
    paymentParseFailed: 2,
    paymentParseFailureRate: 0.2,
    aiTokens7d: 12345,
    aiCalls7d: 9,
    aiDegradations: 3,
    feedbackTotal: 5,
    feedbackPending: 2,
    slowRoutes: <AdminSlowRoute>[
      AdminSlowRoute(method: 'GET', path: '/api/sync/pull', avgMs: 320, count: 12, errors: 1),
    ],
    backup: ServerBackupStatus(
      effectiveKeep: 7,
      keepSource: 'default',
      timezone: 'Asia/Shanghai',
      lastBackup: ServerBackupInfo(
        name: 'b-2026-12-21',
        createdAt: '2026-12-21T03:00:00Z',
        verified: true,
      ),
    ),
  );
  AdminDiagnosticAnswer answer = const AdminDiagnosticAnswer(
    question: '哪项同步失败？',
    answer: '最近失败资源是 goals。',
    evidence: <String>['sync_errors.goals=HTTP 503'],
    uncertainty: '仅基于最近 7 天数据',
    insufficientEvidence: false,
    readOnly: true,
  );

  DateTime _nextExpiry() => DateTime.now().toUtc().add(const Duration(minutes: 30));

  @override
  Future<AdminElevationSession> startElevation({
    required String purpose,
    String targetScope = ElevationScopes.all,
    required String reason,
    required String confirmApiKey,
    int ttlMinutes = 30,
  }) async {
    startCalls.add({
      'purpose': purpose,
      'target_scope': targetScope,
      'reason': reason,
      'confirm_api_key': confirmApiKey,
      'ttl_minutes': ttlMinutes,
    });
    if (failStartMessage != null) throw AdminOpsApiException(403, failStartMessage!);
    return AdminElevationSession(
      id: 'el-fake-1',
      purpose: purpose,
      targetScope: targetScope,
      reason: reason,
      ttlMinutes: ttlMinutes,
      createdAt: DateTime.now().toUtc(),
      expiresAt: _nextExpiry(),
    );
  }

  @override
  Future<AdminElevationSession> renewElevation(
    String id, {
    required String confirmApiKey,
    int ttlMinutes = 30,
    AdminElevationSession? current,
  }) async {
    renewCalls.add({'id': id, 'confirm_api_key': confirmApiKey, 'ttl_minutes': ttlMinutes});
    if (failRenewMessage != null) throw AdminOpsApiException(403, failRenewMessage!);
    return AdminElevationSession(
      id: id,
      purpose: current?.purpose ?? 'diagnostics',
      targetScope: current?.targetScope ?? ElevationScopes.all,
      reason: current?.reason ?? '',
      ttlMinutes: ttlMinutes,
      createdAt: current?.createdAt ?? DateTime.now().toUtc(),
      expiresAt: DateTime.now().toUtc().add(Duration(minutes: ttlMinutes)),
    );
  }

  @override
  Future<ElevationEndResult> endElevation(AdminElevationSession session, {String? elevationReason}) async {
    endCalls.add(session.id);
    return const ElevationEndResult(
      markdown: '# 提权会话审计摘要\n- 用途：诊断\n- 原因：排查同步',
      fromServer: true,
    );
  }

  @override
  Future<ElevationEndResult> revokeElevation(String id) async {
    revokeCalls.add(id);
    return const ElevationEndResult(markdown: '# 已撤销摘要', fromServer: true);
  }

  @override
  Future<AdminAuditResult> listAudit({
    String? fromIso,
    String? toIso,
    String? module,
    String? action,
    int limit = 50,
    int offset = 0,
    String? elevationId,
  }) async {
    auditCalls.add({
      'from': fromIso,
      'to': toIso,
      'module': module,
      'action': action,
      'elevationId': elevationId,
    });
    return auditResult;
  }

  @override
  Future<String> exportAudit({
    required String format,
    required String elevationId,
    String? fromIso,
    String? toIso,
    String? module,
    String? action,
  }) async {
    exportCalls.add({
      'format': format,
      'elevationId': elevationId,
      'module': module,
      'action': action,
    });
    return format == 'json' ? '{"entries":[]}' : exportContent;
  }

  @override
  Future<AdminDiagnosticsSnapshot> fetchDiagnostics({String? elevationId}) async {
    diagnosticsCalls++;
    if (failDiagnostics) throw AdminOpsApiException(404, '服务端暂未提供该接口（旧版服务端）');
    return diagnostics;
  }

  @override
  Future<AdminDiagnosticAnswer> askDiagnostics({
    required String question,
    required String elevationId,
    bool useAi = false,
  }) async {
    askCalls.add({'question': question, 'elevationId': elevationId});
    return AdminDiagnosticAnswer(
      question: question,
      answer: answer.answer,
      evidence: answer.evidence,
      uncertainty: answer.uncertainty,
      insufficientEvidence: answer.insufficientEvidence,
      readOnly: answer.readOnly,
    );
  }
}

void _surface(WidgetTester tester, [Size size = const Size(520, 2600)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('AdminElevationPanel', () {
    testWidgets('表单校验 + 二次校验失败（错误提示，不建立会话，Key 输入清空）', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final store = AdminElevationStore();
      ops.failStartMessage = '二次校验失败：API Key 不正确';
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AdminElevationPanel(ops: ops, store: store),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 说明与 Key 输入框遮挡。
      expect(find.byKey(const ValueKey('elevation-notice')), findsOneWidget);
      expect(find.textContaining('不会展示成员的私人账本'), findsOneWidget);
      final keyField = tester.widget<TextField>(find.byKey(const ValueKey('elevation-key-input')));
      expect(keyField.obscureText, isTrue);

      // 空原因 → 校验失败，不发请求。
      await tester.tap(find.byKey(const ValueKey('elevation-start')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('elevation-error')), findsOneWidget);
      expect(ops.startCalls, isEmpty);

      // 填原因 + Key，但服务端二次校验失败。
      await tester.enterText(find.byKey(const ValueKey('elevation-reason-input')), '排查同步失败');
      await tester.enterText(find.byKey(const ValueKey('elevation-key-input')), 'wrong-key-999');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('elevation-start')));
      await tester.pumpAndSettle();
      expect(ops.startCalls.length, 1);
      expect(ops.startCalls.single['confirm_api_key'], 'wrong-key-999');
      expect(ops.startCalls.single['ttl_minutes'], 30);
      expect(find.byKey(const ValueKey('elevation-error')), findsOneWidget);
      expect(find.textContaining('二次校验失败'), findsOneWidget);
      expect(store.session, isNull);
      expect(find.byKey(const ValueKey('elevation-session-card')), findsNothing);
      // Key 输入框已清空且仍是遮挡状态。
      final cleared = tester.widget<TextField>(find.byKey(const ValueKey('elevation-key-input')));
      expect(cleared.controller!.text, isEmpty);
      expect(cleared.obscureText, isTrue);
    });

    testWidgets('开启成功：显示会话/倒计时；续期需再次校验 Key；结束生成摘要；撤销立即清除', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final store = AdminElevationStore();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AdminElevationPanel(ops: ops, store: store),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 选择用途 audit、范围 module、TTL 20。
      await tester.tap(find.byKey(const ValueKey('elevation-purpose-audit')));
      await tester.tap(find.byKey(const ValueKey('elevation-scope-module')));
      await tester.tap(find.byKey(const ValueKey('elevation-ttl-20')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('elevation-module-input')), 'audit');
      await tester.enterText(find.byKey(const ValueKey('elevation-reason-input')), '导出审计日志');
      await tester.enterText(find.byKey(const ValueKey('elevation-key-input')), 'good-key');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('elevation-start')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(ops.startCalls.single['purpose'], 'audit');
      expect(ops.startCalls.single['target_scope'], 'audit');
      expect(ops.startCalls.single.containsKey('scope'), isFalse);
      expect(ops.startCalls.single.containsKey('target'), isFalse);
      expect(ops.startCalls.single['confirm_api_key'], 'good-key');
      expect(store.session?.id, 'el-fake-1');
      expect(find.byKey(const ValueKey('elevation-session-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('elevation-countdown')), findsOneWidget);
      final countdown = tester.widget<Text>(find.byKey(const ValueKey('elevation-countdown'))).data!;
      expect(countdown, startsWith('剩余 '));

      // 续期：先失败（再次校验 Key 错误），再成功。
      await tester.tap(find.byKey(const ValueKey('elevation-renew')));
      await tester.pump();
      ops.failRenewMessage = 'API Key 不正确';
      await tester.enterText(find.byKey(const ValueKey('elevation-renew-key-input')), 'bad-key');
      await tester.tap(find.byKey(const ValueKey('elevation-renew-confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const ValueKey('elevation-error')), findsOneWidget);
      expect(store.session?.id, 'el-fake-1');
      expect(ops.renewCalls.length, 1);
      expect(ops.renewCalls.single['confirm_api_key'], 'bad-key');

      ops.failRenewMessage = null;
      await tester.enterText(find.byKey(const ValueKey('elevation-renew-key-input')), 'good-key');
      await tester.tap(find.byKey(const ValueKey('elevation-renew-confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ops.renewCalls.length, 2);
      expect(ops.renewCalls.last['confirm_api_key'], 'good-key');
      expect(store.session?.ttlMinutes, 20);
      expect(find.byKey(const ValueKey('elevation-error')), findsNothing);

      // 结束并生成摘要：会话清除，摘要显示。
      await tester.tap(find.byKey(const ValueKey('elevation-end')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ops.endCalls, ['el-fake-1']);
      expect(store.session, isNull);
      expect(find.byKey(const ValueKey('elevation-session-card')), findsNothing);
      expect(find.byKey(const ValueKey('elevation-summary')), findsOneWidget);
      expect(find.textContaining('# 提权会话审计摘要'), findsOneWidget);
      expect(find.byKey(const ValueKey('elevation-summary-copy')), findsOneWidget);

      // 重新开启后立即撤销。
      await tester.enterText(find.byKey(const ValueKey('elevation-reason-input')), '再次开启');
      await tester.enterText(find.byKey(const ValueKey('elevation-key-input')), 'good-key');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('elevation-start')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(store.session, isNotNull);
      final renewedCount = ops.startCalls.length;
      expect(renewedCount, 2);
      await tester.tap(find.byKey(const ValueKey('elevation-revoke')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ops.revokeCalls, ['el-fake-1']);
      expect(store.session, isNull);
      expect(find.byKey(const ValueKey('elevation-session-card')), findsNothing);
    });

    testWidgets('到期自动清除：倒计时 tick 检测到过期后清除会话并提示', (tester) async {
      _surface(tester);
      var now = DateTime.utc(2026, 12, 21, 10, 0, 0);
      final store = AdminElevationStore(clock: () => now);
      store.setSession(AdminElevationSession(
        id: 'el-expire',
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        reason: '短时诊断',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 5)),
      ));
      final ops = _FakeOps();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AdminElevationPanel(ops: ops, store: store),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byKey(const ValueKey('elevation-session-card')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('elevation-countdown'))).data,
        '剩余 05:00',
      );

      now = now.add(const Duration(minutes: 6));
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
      expect(store.session, isNull);
      expect(find.byKey(const ValueKey('elevation-session-card')), findsNothing);
      expect(find.textContaining('已过期'), findsOneWidget);
    });

    testWidgets('成员范围：选择目标成员与模块范围输入', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final store = AdminElevationStore();
      // 使用可倒计时但不自动过期的会话（30 分钟后到期）。
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AdminElevationPanel(
              ops: ops,
              store: store,
              members: const [
                AdminMember(id: 'm2', name: '小满'),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('elevation-scope-member')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('elevation-member-m2')));
      await tester.enterText(find.byKey(const ValueKey('elevation-reason-input')), '检查成员同步');
      await tester.enterText(find.byKey(const ValueKey('elevation-key-input')), 'good-key');
      await tester.tap(find.byKey(const ValueKey('elevation-start')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(ops.startCalls.single['purpose'], 'diagnostics');
      expect(ops.startCalls.single['target_scope'], 'm2');
      expect(ops.startCalls.single.containsKey('scope'), isFalse);
      expect(ops.startCalls.single.containsKey('target'), isFalse);
      store.clear();
    });
  });

  group('AdminAuditPage', () {
    testWidgets('筛选触发查询；缺少审计提权时导出给出提示且不发请求', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      ops.auditResult = const AdminAuditResult(entries: <AdminAuditEntry>[
        AdminAuditEntry(
          id: 'a-1',
          at: '2026-12-21T09:00:00Z',
          operator: '管理员阿澈',
          module: 'audit',
          purpose: 'audit_export',
          scope: 'all',
          summary: '导出审计日志',
          result: 'ok',
          aiBasis: '只读',
        ),
        AdminAuditEntry(
          id: 'a-2',
          at: '2026-12-21T09:05:00Z',
          operator: '管理员阿澈',
          module: 'diagnostics',
          purpose: 'ask',
          summary: 'AI 诊断失败',
          result: 'failed',
        ),
      ]);
      final store = AdminElevationStore();
      addTearDown(store.clear);
      await tester.pumpWidget(MaterialApp(
        home: AdminAuditPage(ops: ops, store: store),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('audit-entry-a-1')), findsOneWidget);
      expect(find.textContaining('操作者：管理员阿澈'), findsWidgets);
      expect(find.textContaining('AI 依据：只读'), findsOneWidget);
      expect(find.textContaining('失败：failed'), findsOneWidget);

      // 筛选模块 diagnostics。
      await tester.tap(find.byKey(const ValueKey('audit-filter-module-diagnostics')));
      await tester.pumpAndSettle();
      expect(ops.auditCalls.last['module'], 'diagnostics');
      // 时间筛选 24h。
      await tester.tap(find.byKey(const ValueKey('audit-filter-range-24h')));
      await tester.pumpAndSettle();
      expect(ops.auditCalls.last['from'], isNotNull);
      // 结果筛选失败（客户端本地筛选，不重新请求，也不向服务端发送 result 参数）。
      final callsBeforeResult = ops.auditCalls.length;
      await tester.tap(find.byKey(const ValueKey('audit-filter-result-failed')));
      await tester.pumpAndSettle();
      expect(ops.auditCalls.length, callsBeforeResult, reason: '结果筛选在客户端完成');
      expect(ops.auditCalls.last.containsKey('result'), isFalse);
      expect(find.byKey(const ValueKey('audit-entry-a-1')), findsNothing);
      expect(find.byKey(const ValueKey('audit-entry-a-2')), findsOneWidget);

      expect(find.byKey(const ValueKey('audit-elevation-hint')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('audit-export-md')));
      await tester.pumpAndSettle();
      expect(ops.exportCalls, isEmpty);
      expect(find.byKey(const ValueKey('audit-export-error')), findsOneWidget);
      expect(find.textContaining('用途为「审计」'), findsWidgets);
    });

    testWidgets('有审计提权：导出 Markdown 展示预览并保存到本地目录；用途不符仍提示', (tester) async {
      _surface(tester);
      final dir = Directory.systemTemp.createTempSync('lifeos_audit_export_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final ops = _FakeOps();
      final now = DateTime.utc(2026, 12, 21, 10);
      final store = AdminElevationStore(clock: () => now);
      addTearDown(store.clear);
      store.setSession(AdminElevationSession(
        id: 'el-audit',
        purpose: 'audit',
        targetScope: 'audit',
        reason: '导出',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpWidget(MaterialApp(
        home: AdminAuditPage(ops: ops, store: store, exportDirectory: dir.path, now: now),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('audit-elevation-active')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('audit-export-md')));
      await tester.pumpAndSettle();
      expect(ops.exportCalls.single['format'], 'md');
      expect(ops.exportCalls.single['elevationId'], 'el-audit');
      expect(ops.exportCalls.single.containsKey('result'), isFalse);
      expect(find.byKey(const ValueKey('audit-export-preview')), findsOneWidget);
      expect(find.textContaining('记录 1'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('audit-export-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('audit-export-path')), findsOneWidget);
      final files = dir.listSync().whereType<File>().toList();
      expect(files.length, 1);
      expect(files.first.path.endsWith('.md'), isTrue);
      expect(files.first.readAsStringSync(), contains('审计导出'));

      // 状态切到「用途不符」：会话换成 diagnostics。
      store.setSession(AdminElevationSession(
        id: 'el-diag',
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        reason: '诊断',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('audit-export-json')));
      await tester.pumpAndSettle();
      expect(ops.exportCalls.length, 1);
      expect(find.textContaining('当前提权用途为「诊断」'), findsOneWidget);

      // 用途正确但范围不匹配（audit 但 target_scope=diagnostics）：本地提示且不发请求。
      store.setSession(AdminElevationSession(
        id: 'el-audit-bad',
        purpose: 'audit',
        targetScope: 'diagnostics',
        reason: '导出',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('audit-export-md')));
      await tester.pumpAndSettle();
      expect(ops.exportCalls.length, 1);
      expect(find.byKey(const ValueKey('audit-export-error')), findsOneWidget);
      expect(find.textContaining('不包含导出目标 audit'), findsWidgets);
      store.clear();
    });
  });

  group('AdminDiagnosticsPage', () {
    testWidgets('渲染服务端诊断快照（失败资源/慢接口/支付/AI/备份/意见）', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final store = AdminElevationStore();
      await tester.pumpWidget(MaterialApp(home: AdminDiagnosticsPage(ops: ops, store: store)));
      await tester.pumpAndSettle();
      expect(ops.diagnosticsCalls, 1);
      expect(find.byKey(const ValueKey('diag-server-section')), findsOneWidget);
      expect(find.textContaining('版本 1.6.0'), findsOneWidget);
      expect(find.textContaining('goals'), findsWidgets);
      expect(find.textContaining('GET /api/sync/pull'), findsWidgets);
      expect(tester.widget<Text>(find.byKey(const ValueKey('diag-payment'))).data, contains('解析失败 2'));
      expect(tester.widget<Text>(find.byKey(const ValueKey('diag-ai'))).data, contains('降级 3'));
      expect(tester.widget<Text>(find.byKey(const ValueKey('diag-backup'))).data, contains('b-2026-12-21'));
      expect(tester.widget<Text>(find.byKey(const ValueKey('diag-feedback'))).data, contains('待处理 2'));
      expect(find.byKey(const ValueKey('diag-readonly-notice')), findsOneWidget);
    });

    testWidgets('旧服务端 404：优雅降级显示本机已知信息', (tester) async {
      _surface(tester);
      final ops = _FakeOps()..failDiagnostics = true;
      final store = AdminElevationStore();
      final state = AppState();
      addTearDown(state.dispose);
      state.serverUrl = '';
      state.apiKey = '';
      state.syncErrors['goals'] = 'HTTP 503';
      await tester.pumpWidget(MaterialApp(
        home: AdminDiagnosticsPage(ops: ops, store: store, state: state),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('diag-fallback')), findsOneWidget);
      expect(find.byKey(const ValueKey('diag-error')), findsOneWidget);
      expect(find.byKey(const ValueKey('diag-failed-resources')), findsOneWidget);
      expect(find.textContaining('旧版服务端'), findsOneWidget);
      expect(find.byKey(const ValueKey('diag-retry')), findsOneWidget);
    });

    testWidgets('AI 只读问答：无诊断提权提示；有提权返回答案/证据/不确定性', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final now = DateTime.utc(2026, 12, 21, 10);
      final store = AdminElevationStore(clock: () => now);
      addTearDown(store.clear);
      await tester.pumpWidget(MaterialApp(home: AdminDiagnosticsPage(ops: ops, store: store)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('diag-sample-0')));
      await tester.pumpAndSettle();
      expect(ops.askCalls, isEmpty);
      expect(find.byKey(const ValueKey('diag-ask-hint')), findsOneWidget);
      expect(find.textContaining('用途为「诊断」'), findsOneWidget);

      store.setSession(AdminElevationSession(
        id: 'el-diag',
        purpose: 'diagnostics',
        targetScope: 'diagnostics',
        reason: '诊断',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('diag-sample-0')));
      await tester.pumpAndSettle();
      expect(ops.askCalls.single['elevationId'], 'el-diag');
      expect(ops.askCalls.single['question'], '哪项同步失败？');
      expect(find.byKey(const ValueKey('diag-answer-card')), findsOneWidget);
      expect(find.textContaining('最近失败资源是 goals'), findsOneWidget);
      expect(find.textContaining('sync_errors.goals=HTTP 503'), findsOneWidget);
      expect(find.textContaining('仅基于最近 7 天数据'), findsOneWidget);
      expect(find.textContaining('只读：本次问答未修改任何数据'), findsOneWidget);

      // 用途正确但范围不匹配（target_scope=audit）：本地提示，不发请求。
      store.setSession(AdminElevationSession(
        id: 'el-diag-bad',
        purpose: 'diagnostics',
        targetScope: 'audit',
        reason: '诊断',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('diag-sample-1')));
      await tester.pumpAndSettle();
      expect(ops.askCalls.length, 1);
      expect(find.textContaining('不包含 diagnostics'), findsOneWidget);
      store.clear();
    });
  });

  testWidgets('AdminElevationPage 独立页渲染提权面板', (tester) async {
    _surface(tester);
    final ops = _FakeOps();
    final store = AdminElevationStore();
    await tester.pumpWidget(MaterialApp(home: AdminElevationPage(ops: ops, store: store)));
    await tester.pumpAndSettle();
    expect(find.text('管理员提权与审计'), findsOneWidget);
    expect(find.byKey(const ValueKey('elevation_panel')), findsOneWidget);
    expect(find.byKey(const ValueKey('elevation-key-input')), findsOneWidget);
  });
}
