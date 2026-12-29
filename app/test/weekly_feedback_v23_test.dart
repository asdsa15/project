// v1.6 §13.5 / §13.1 / §10.6 UI 测试：
// 家庭意见箱（成员隐私/管理员筛选与审阅/私人备注）、反馈页可选发送意见箱（成功/离线/失败不自动重试）、
// 每周维护报告（确定性统计与 AI 建议分区、样本不足、AI 回退、暂停、审阅、导出）、
// 服务端备份状态（成员提示/管理员展示/失败降级）、管理员控制台功能实验范围与治理 Tab。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/admin_console_page.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/settings/family_feedback_inbox_page.dart';
import 'package:lifeos_app/pages/settings/feedback_page.dart';
import 'package:lifeos_app/pages/settings/health_center_page.dart';
import 'package:lifeos_app/pages/settings/server_backup_status_card.dart';
import 'package:lifeos_app/pages/settings/settings_search_page.dart';
import 'package:lifeos_app/pages/admin/admin_weekly_report_page.dart';
import 'package:lifeos_app/services/admin_ops_service.dart';
import 'package:lifeos_app/services/admin_service.dart';
import 'package:lifeos_app/services/announcement_service.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeOps extends AdminOpsService {
  _FakeOps() : super(baseUrl: 'http://fake.local', apiKey: 'k');

  List<FamilyFeedbackItem> feedback = <FamilyFeedbackItem>[];
  final List<Map<String, dynamic>> submitCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> listFeedbackCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> updateFeedbackCalls = <Map<String, dynamic>>[];
  String? failSubmitMessage;

  WeeklyMaintenanceList weeklyList = const WeeklyMaintenanceList(reports: <WeeklyMaintenanceReport>[]);
  WeeklyMaintenanceReport? generatedReport;
  final List<Map<String, dynamic>> runCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> weeklyUpdateCalls = <Map<String, dynamic>>[];
  final List<bool> pauseCalls = <bool>[];
  final List<Map<String, dynamic>> weeklyExportCalls = <Map<String, dynamic>>[];
  String weeklyExportMarkdown = '';

  AdminDiagnosticsSnapshot snapshot = const AdminDiagnosticsSnapshot(
    available: true,
    source: 'health',
    status: 'ok',
    version: '1.6.0',
  );
  bool failDiagnostics = false;
  List<FeatureExperiment> experiments = <FeatureExperiment>[];
  final List<Map<String, dynamic>> experimentUpdateCalls = <Map<String, dynamic>>[];
  ServerBackupStatus backupStatus = const ServerBackupStatus();

  @override
  Future<FamilyFeedbackItem> submitFamilyFeedback({
    required String category,
    required String text,
    String page = '',
    String action = '',
    String appVersion = '',
  }) async {
    submitCalls.add({
      'category': category,
      'text': text,
      'page': page,
      'action': action,
      'app_version': appVersion,
    });
    if (failSubmitMessage != null) throw AdminOpsApiException(500, failSubmitMessage!);
    return FamilyFeedbackItem(
      id: 'fb-new',
      ownerId: 'm1',
      category: category,
      text: text,
      status: FamilyFeedbackStatuses.open,
      createdAt: '2026-12-21T10:00:00Z',
      page: page,
      action: action,
      appVersion: appVersion,
    );
  }

  @override
  Future<List<FamilyFeedbackItem>> listFamilyFeedback({
    String? category,
    String? status,
    bool all = false,
  }) async {
    listFeedbackCalls.add({'category': category, 'status': status, 'all': all});
    return List<FamilyFeedbackItem>.of(feedback);
  }

  @override
  Future<FamilyFeedbackItem?> updateFamilyFeedback(
    String id, {
    required String status,
  }) async {
    updateFeedbackCalls.add({'id': id, 'status': status});
    for (final it in feedback) {
      if (it.id == id) {
        return it.copyWith(status: status);
      }
    }
    return null;
  }

  @override
  Future<WeeklyMaintenanceList> listWeeklyReports() async => weeklyList;

  @override
  Future<WeeklyMaintenanceReport?> generateWeeklyReport({
    bool useAi = false,
    String? elevationId,
  }) async {
    runCalls.add({'useAi': useAi, 'elevationId': elevationId});
    return generatedReport;
  }

  @override
  Future<WeeklyMaintenanceReport?> updateWeeklyReport(
    String id, {
    String? reviewStatus,
    String? reviewNote,
  }) async {
    weeklyUpdateCalls.add({'id': id, 'reviewStatus': reviewStatus, 'reviewNote': reviewNote});
    for (final r in weeklyList.reports) {
      if (r.id == id) return r.copyWith(reviewStatus: reviewStatus, reviewNote: reviewNote);
    }
    if (generatedReport != null && generatedReport!.id == id) {
      return generatedReport!.copyWith(reviewStatus: reviewStatus, reviewNote: reviewNote);
    }
    return null;
  }

  @override
  Future<bool> setWeeklyPaused(bool paused) async {
    pauseCalls.add(paused);
    return paused;
  }

  @override
  Future<String> exportWeeklyReport(String id, {String format = 'md'}) async {
    weeklyExportCalls.add({'id': id, 'format': format});
    return weeklyExportMarkdown;
  }

  @override
  Future<AdminDiagnosticsSnapshot> fetchDiagnostics({String? elevationId}) async {
    if (failDiagnostics) throw AdminOpsApiException(404, 'not found');
    return snapshot;
  }

  @override
  Future<List<FeatureExperiment>> listExperiments() async => experiments;

  @override
  Future<FeatureExperiment> updateExperiment(
    String featureId, {
    required String scope,
    List<String> memberIds = const <String>[],
  }) async {
    experimentUpdateCalls.add({'id': featureId, 'scope': scope, 'memberIds': memberIds});
    return FeatureExperiment(id: featureId, scope: scope, memberIds: memberIds);
  }

  @override
  Future<ServerBackupStatus> getServerBackupStatus() async => backupStatus;
}

class _FakeAdminService extends AdminService {
  _FakeAdminService() : super(baseUrl: 'http://fake.local', apiKey: 'k');

  @override
  Future<AdminOverview> getOverview() async => const AdminOverview(
        membersTotal: 2,
        membersActive: 2,
        membersOnline: 1,
        dbSizeBytes: 1024 * 1024,
        uploadsSizeBytes: 2048,
        aiTokens7d: 100,
        version: '1.6.0',
      );

  @override
  Future<List<AdminMember>> listMembers() async => const <AdminMember>[
        AdminMember(id: 'm-admin', name: '管理员阿澈', role: 'admin'),
        AdminMember(id: 'm2', name: '小满', role: 'member'),
      ];

  @override
  Future<List<AdminBackup>> listBackups() async => const <AdminBackup>[];

  @override
  Future<List<Announcement>> listAnnouncements({bool includeDeleted = false}) async =>
      const <Announcement>[];
}

class _FakeState extends AppState {
  _FakeState({bool admin = false, bool configured = true}) {
    serverUrl = configured ? 'http://127.0.0.1:9' : '';
    apiKey = configured ? 'member-key' : '';
    currentMember = <String, dynamic>{
      'id': admin ? 'm-admin' : 'm1',
      'name': admin ? '管理员阿澈' : '小满',
      'role': admin ? 'admin' : 'member',
    };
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

  group('家庭意见箱页面', () {
    testWidgets('成员：只看到自己的意见与私人备注；无管理员筛选/操作；可提交（正文脱敏）', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      ops.feedback = <FamilyFeedbackItem>[
        const FamilyFeedbackItem(
          id: 'fb-m1',
          ownerId: 'm1',
          ownerName: '小满',
          category: 'idea',
          text: '想要周报导出',
          status: 'triaged',
          createdAt: '2026-12-21T08:00:00Z',
        ),
        const FamilyFeedbackItem(
          id: 'fb-m2',
          ownerId: 'm2',
          ownerName: '爸爸',
          category: 'fault',
          text: '爸爸的私密意见',
          status: 'open',
        ),
      ];
      final state = _FakeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: FamilyFeedbackInboxPage(state: state, ops: ops)));
      await tester.pumpAndSettle();

      expect(find.textContaining('成员只能看到自己提交的内容'), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-item-fb-m1')), findsOneWidget);
      expect(find.textContaining('想要周报导出'), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('inbox-status-fb-m1'))).data, '已审阅');
      // 普通成员只请求自己的反馈（all=false），且服务端不返回他人数据时客户端仍二次过滤。
      expect(ops.listFeedbackCalls.single['all'], isFalse);
      expect(find.byKey(const ValueKey('inbox-item-fb-m2')), findsNothing);
      expect(find.textContaining('爸爸的私密意见'), findsNothing);
      // 管理员筛选与操作不可见。
      expect(find.byKey(const ValueKey('inbox-filter-owner')), findsNothing);
      expect(find.byKey(const ValueKey('inbox-mark-done-fb-m1')), findsNothing);
      expect(find.byKey(const ValueKey('inbox-note-fb-m1')), findsNothing);

      // 提交意见：分类想法 + 含密钥文本自动脱敏。
      await tester.tap(find.byKey(const ValueKey('inbox-new')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inbox-cat-idea')));
      await tester.enterText(find.byKey(const ValueKey('inbox-text-input')), '希望支持 X-API-Key: leak12345');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inbox-submit')));
      await tester.pumpAndSettle();
      expect(ops.submitCalls.length, 1);
      expect(ops.submitCalls.single['category'], 'idea');
      expect(ops.submitCalls.single['text'], isNot(contains('leak12345')));
      expect(ops.submitCalls.single['text'], contains('已脱敏'));
      expect(ops.submitCalls.single['page'], '家庭意见箱');
      expect(ops.submitCalls.single['action'], 'submit');
      expect(ops.submitCalls.single['app_version'], isNotEmpty);
      expect(ops.submitCalls.single.containsKey('platform'), isFalse);
      expect(ops.submitCalls.single.containsKey('source_category'), isFalse);
    });

    testWidgets('管理员：all=1 查看全部、可按分类/状态筛选、标记状态（仅发送 status）且无备注编辑', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      ops.feedback = <FamilyFeedbackItem>[
        const FamilyFeedbackItem(
          id: 'fb-1',
          ownerId: 'm1',
          ownerName: '小满',
          category: 'fault',
          text: '同步失败',
          status: 'open',
          createdAt: '2026-12-21T08:00:00Z',
        ),
        const FamilyFeedbackItem(
          id: 'fb-2',
          ownerId: 'm2',
          ownerName: '爸爸',
          category: 'good',
          text: '快递取件码很好用',
          status: 'done',
        ),
      ];
      final state = _FakeState(admin: true);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: FamilyFeedbackInboxPage(state: state, ops: ops)));
      await tester.pumpAndSettle();

      expect(ops.listFeedbackCalls.first['all'], isTrue, reason: '管理员以 all=1 获取全部反馈');
      expect(find.byKey(const ValueKey('inbox-filter-owner')), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-item-fb-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-item-fb-2')), findsOneWidget);
      expect(find.textContaining('来自：小满'), findsOneWidget);
      // 服务端不支持备注字段：界面不再提供备注编辑。
      expect(find.byKey(const ValueKey('inbox-note-fb-1')), findsNothing);

      // 分类筛选 → 只显示故障。
      await tester.tap(find.byKey(const ValueKey('inbox-filter-category-fault')));
      await tester.pumpAndSettle();
      expect(ops.listFeedbackCalls.last['category'], 'fault');
      expect(find.byKey(const ValueKey('inbox-item-fb-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-item-fb-2')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('inbox-filter-category-all')));
      await tester.pumpAndSettle();

      // 状态筛选 已完成（服务端枚举 done）。
      await tester.tap(find.byKey(const ValueKey('inbox-filter-status-done')));
      await tester.pumpAndSettle();
      expect(ops.listFeedbackCalls.last['status'], 'done');
      expect(find.byKey(const ValueKey('inbox-item-fb-2')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('inbox-filter-status-all')));
      await tester.pumpAndSettle();

      // 标记已完成：仅发送 {status: done}。
      await tester.tap(find.byKey(const ValueKey('inbox-mark-done-fb-1')));
      await tester.pumpAndSettle();
      expect(ops.updateFeedbackCalls.last['id'], 'fb-1');
      expect(ops.updateFeedbackCalls.last['status'], 'done');
      expect(ops.updateFeedbackCalls.last.keys.toSet(), <String>{'id', 'status'});
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('inbox-status-fb-1'))).data,
        '已完成',
      );

      // 标记已审阅 → triaged；不处理 → wontfix。
      await tester.tap(find.byKey(const ValueKey('inbox-mark-reviewed-fb-1')));
      await tester.pumpAndSettle();
      expect(ops.updateFeedbackCalls.last['status'], 'triaged');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('inbox-status-fb-1'))).data,
        '已审阅',
      );
      await tester.tap(find.byKey(const ValueKey('inbox-mark-rejected-fb-1')));
      await tester.pumpAndSettle();
      expect(ops.updateFeedbackCalls.last['status'], 'wontfix');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('inbox-status-fb-1'))).data,
        '不处理',
      );
      // 状态筛选枚举键覆盖 open/triaged/done/wontfix。
      expect(find.byKey(const ValueKey('inbox-filter-status-open')), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-filter-status-triaged')), findsOneWidget);
      expect(find.byKey(const ValueKey('inbox-filter-status-wontfix')), findsOneWidget);
    });

    testWidgets('成员未连接/发送失败：显示未发送提示，不自动重试', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      ops.failSubmitMessage = '服务器暂不可用';
      final state = _FakeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: FamilyFeedbackInboxPage(state: state, ops: ops)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('inbox-new')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('inbox-text-input')), '导出失败');
      await tester.tap(find.byKey(const ValueKey('inbox-submit')));
      await tester.pumpAndSettle();
      expect(ops.submitCalls.length, 1);
      final submitErr = tester.widget<Text>(find.byKey(const ValueKey('inbox-submit-error')));
      expect(submitErr.data, contains('未发送'));
      expect(submitErr.data, contains('服务器暂不可用'));
      expect(ops.submitCalls.length, 1, reason: '不自动重试');
    });
  });

  group('FeedbackPage 家庭意见箱选项', () {
    testWidgets('默认关闭；开启后发送四分类映射 + 脱敏正文；成功后显示已发送', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final state = _FakeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: FeedbackPage(state: state, ops: ops)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('feedback_v23_inbox_switch')), findsOneWidget);
      expect(find.byKey(const ValueKey('feedback_v23_inbox_submit')), findsNothing);
      expect(ops.submitCalls, isEmpty);

      await tester.tap(find.byKey(const ValueKey('feedback_v23_category_想法')));
      await tester.enterText(find.byKey(const ValueKey('feedback_v23_text_field')), '希望支持 X-API-Key: leak12345');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_switch')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.pumpAndSettle();
      expect(ops.submitCalls.length, 1);
      expect(ops.submitCalls.single['category'], '想法');
      expect(ops.submitCalls.single['text'], isNot(contains('leak12345')));
      expect(ops.submitCalls.single['text'], contains('已脱敏'));
      expect(ops.submitCalls.single['text'], isNot(contains('member-key')));
      expect(ops.submitCalls.single['page'], '意见反馈');
      final status = tester.widget<Text>(find.byKey(const ValueKey('feedback_v23_inbox_status'))).data!;
      expect(status, contains('已发送给家庭意见箱'));
    });

    testWidgets('离线：显示未发送（离线）并保留本机副本；失败同样提示不自动重试', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      final offlineState = _FakeState(configured: false);
      addTearDown(offlineState.dispose);
      await tester.pumpWidget(MaterialApp(home: FeedbackPage(key: const ValueKey('feedback_page_offline'), state: offlineState, ops: ops)));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('feedback_v23_text_field')), '离线反馈');
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('feedback_v23_inbox_switch')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_switch')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.pumpAndSettle();
      expect(ops.submitCalls, isEmpty);
      final status = tester.widget<Text>(find.byKey(const ValueKey('feedback_v23_inbox_status'))).data!;
      expect(status, contains('未发送（离线）'));
      expect(status, contains('不会自动重试'));

      // 在线但服务端失败。
      final failingOps = _FakeOps()..failSubmitMessage = '服务器暂不可用';
      final onlineState = _FakeState();
      addTearDown(onlineState.dispose);
      await tester.pumpWidget(MaterialApp(home: FeedbackPage(key: const ValueKey('feedback_page_online'), state: onlineState, ops: failingOps)));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('feedback_v23_text_field')), '在线失败');
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('feedback_v23_inbox_switch')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_switch')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('feedback_v23_inbox_submit')));
      await tester.pumpAndSettle();
      expect(failingOps.submitCalls.length, 1);
      final failStatus = tester.widget<Text>(find.byKey(const ValueKey('feedback_v23_inbox_status'))).data!;
      expect(failStatus, contains('未发送：服务器暂不可用'));
      expect(failStatus, contains('不会自动重试'));
    });
  });

  group('每周维护报告页面', () {
    WeeklyMaintenanceReport _report1() => const WeeklyMaintenanceReport(
          id: 'w-1',
          periodStart: '2026-12-14',
          periodEnd: '2026-12-20',
          createdAt: '2026-12-21T03:00:00Z',
          useAi: true,
          sufficient: true,
          reviewStatus: 'pending',
          stats: WeeklyMaintenanceStats(
            anomalies: '3',
            slowestSample: 'GET /api/sync/pull 320ms',
            backlog: '1',
            capacity: 'db 10MB',
            cost: '¥1.20',
            duplicateFeedback: '2',
          ),
          ai: WeeklyAiAdvice(
            summary: '本周以 goals 同步失败为主',
            hypotheses: <String>['同步失败集中在 goals'],
            evidence: <String>['sync_errors.goals=503'],
            minimalVerification: <String>['重试 goals 单资源'],
            existingFeatures: <String>['仅重试失败项'],
            nextWeek: <String>['观察 goals 失败率'],
          ),
        );

    WeeklyMaintenanceReport _report2() => const WeeklyMaintenanceReport(
          id: 'w-2',
          createdAt: '2026-12-21T04:00:00Z',
          useAi: true,
          sufficient: false,
          aiError: 'insufficient_samples',
        );

    testWidgets('报告分区：确定性统计 / AI 建议 / 样本不足 / AI 回退 / 不自动改动声明', (tester) async {
      _surface(tester);
      final ops = _FakeOps()
        ..weeklyList = WeeklyMaintenanceList(reports: <WeeklyMaintenanceReport>[_report1(), _report2()]);
      await tester.pumpWidget(MaterialApp(home: AdminWeeklyReportPage(ops: ops)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('weekly-no-auto-change')), findsOneWidget);
      expect(find.textContaining('报告不自动改动排期与业务'), findsWidgets);
      expect(find.byKey(const ValueKey('weekly-report-w-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-stats-w-1')), findsOneWidget);
      expect(find.text('异常次数'), findsOneWidget);
      // AI 分区字段。
      expect(find.byKey(const ValueKey('weekly-ai-hypotheses-w-1')), findsOneWidget);
      expect(find.textContaining('同步失败集中在 goals'), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-evidence-w-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-verify-w-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-existing-w-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-next-w-1')), findsOneWidget);
      // 样本不足 + AI 回退。
      expect(find.byKey(const ValueKey('weekly-insufficient-notice-w-2')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-fallback-w-2')), findsOneWidget);
      expect(find.textContaining('insufficient_samples'), findsOneWidget);
    });

    testWidgets('立即生成（AI 开关需 weekly 提权）+ 样本不足提示；暂停开关；审阅与备注；导出 Markdown', (tester) async {
      _surface(tester);
      final dir = Directory.systemTemp.createTempSync('lifeos_weekly_export_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } catch (_) {}
      });
      final ops = _FakeOps()
        ..weeklyList = WeeklyMaintenanceList(reports: <WeeklyMaintenanceReport>[_report1()]);
      ops.generatedReport = const WeeklyMaintenanceReport(
        id: 'w-3',
        useAi: true,
        sufficient: false,
        aiError: 'ai_timeout',
        stats: WeeklyMaintenanceStats(anomalies: '1', sufficient: false),
      );
      final now = DateTime.utc(2026, 12, 21, 10);
      final store = AdminElevationStore(clock: () => now);
      addTearDown(store.clear);
      store.setSession(AdminElevationSession(
        id: 'el-weekly',
        purpose: 'weekly',
        targetScope: 'weekly',
        reason: '生成周报 AI 分析',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpWidget(MaterialApp(
        home: AdminWeeklyReportPage(ops: ops, exportDirectory: dir.path, store: store),
      ));
      await tester.pumpAndSettle();

      // 暂停开关（PATCH /settings）。
      await tester.tap(find.byKey(const ValueKey('weekly-paused-switch')));
      await tester.pumpAndSettle();
      expect(ops.pauseCalls, [true]);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('weekly-paused-label'))).data,
        contains('当前已暂停'),
      );

      // 开启 AI 开关并立即生成（带 weekly 提权会话；返回样本不足 + AI 失败）。
      await tester.tap(find.byKey(const ValueKey('weekly-ai-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('weekly-run')));
      await tester.pumpAndSettle();
      expect(ops.runCalls.length, 1);
      expect(ops.runCalls.single['useAi'], isTrue);
      expect(ops.runCalls.single['elevationId'], 'el-weekly');
      expect(find.byKey(const ValueKey('weekly-run-notice')), findsOneWidget);
      expect(find.textContaining('样本不足'), findsWidgets);
      expect(find.byKey(const ValueKey('weekly-insufficient-notice')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-report-w-3')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-ai-fallback-w-3')), findsOneWidget);

      // 审阅状态 + 备注（POST /:id/review，strict status/notes）。
      await tester.tap(find.byKey(const ValueKey('weekly-review-w-1')));
      await tester.pumpAndSettle();
      expect(ops.weeklyUpdateCalls.last['id'], 'w-1');
      expect(ops.weeklyUpdateCalls.last['reviewStatus'], 'reviewed');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('weekly-review-status-w-1'))).data,
        '已审阅',
      );
      await tester.tap(find.byKey(const ValueKey('weekly-review-note-w-1')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('weekly-review-note-input')), '下周跟进 goals');
      await tester.tap(find.byKey(const ValueKey('weekly-review-note-save')));
      await tester.pumpAndSettle();
      expect(ops.weeklyUpdateCalls.last['reviewNote'], '下周跟进 goals');
      expect(find.textContaining('下周跟进 goals'), findsWidgets);

      // 导出 Markdown：优先请求服务端 export?format=md（纯文本），为空时回退本地生成。
      await tester.tap(find.byKey(const ValueKey('weekly-export-w-1')));
      await tester.pumpAndSettle();
      expect(ops.weeklyExportCalls.single['id'], 'w-1');
      expect(ops.weeklyExportCalls.single['format'], 'md');
      expect(find.byKey(const ValueKey('weekly-markdown-preview')), findsOneWidget);
      expect(find.textContaining('## 确定性统计'), findsWidgets);
      expect(find.textContaining('## AI 建议'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('weekly-markdown-save')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('weekly-markdown-path')), findsOneWidget);
      final files = dir.listSync().whereType<File>().toList();
      expect(files.length, 1);
      expect(files.first.path.endsWith('.md'), isTrue);
      expect(files.first.readAsStringSync(), contains('报告不自动改动排期与业务'));
      await tester.tap(find.byKey(const ValueKey('weekly-markdown-copy')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('weekly-markdown-close')));
      await tester.pumpAndSettle();
    });

    testWidgets('生成周报：非 AI 无需提权；AI 缺少 weekly 提权时提示并引导开启，不发请求', (tester) async {
      _surface(tester);
      final ops = _FakeOps()
        ..weeklyList = WeeklyMaintenanceList(reports: <WeeklyMaintenanceReport>[_report1()]);
      ops.generatedReport = const WeeklyMaintenanceReport(id: 'w-plain', sufficient: true);
      final store = AdminElevationStore();
      addTearDown(store.clear);
      await tester.pumpWidget(MaterialApp(
        home: AdminWeeklyReportPage(ops: ops, store: store),
      ));
      await tester.pumpAndSettle();

      // 非 AI：直接生成，无需提权。
      await tester.tap(find.byKey(const ValueKey('weekly-run')));
      await tester.pumpAndSettle();
      expect(ops.runCalls.length, 1);
      expect(ops.runCalls.single['useAi'], isFalse);
      expect(ops.runCalls.single['elevationId'], isNull);

      // AI：无提权会话 → 本地引导，不发请求。
      await tester.tap(find.byKey(const ValueKey('weekly-ai-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('weekly-run')));
      await tester.pumpAndSettle();
      expect(ops.runCalls.length, 1, reason: '缺少 weekly 提权不得发起 AI 生成请求');
      expect(find.byKey(const ValueKey('weekly-run-notice')), findsOneWidget);
      expect(find.textContaining('临时提权'), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-open-elevation')), findsOneWidget);

      // 用途正确但范围不包含 weekly：同样本地拒绝。
      final now = DateTime.utc(2026, 12, 21, 10);
      final store2 = AdminElevationStore(clock: () => now);
      addTearDown(store2.clear);
      store2.setSession(AdminElevationSession(
        id: 'el-audit',
        purpose: 'audit',
        targetScope: 'audit',
        reason: '导出',
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 30)),
      ));
      await tester.pumpWidget(MaterialApp(
        home: AdminWeeklyReportPage(ops: ops, store: store2, key: const ValueKey('weekly_scoped')),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('weekly-ai-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('weekly-run')));
      await tester.pumpAndSettle();
      expect(ops.runCalls.length, 1);
      expect(find.textContaining('用途「每周维护报告」'), findsOneWidget);
    });

    testWidgets('加载失败显示错误与重试', (tester) async {
      _surface(tester);
      final ops = _FakeOps();
      // 服务端不可用：listWeeklyReports 默认实现会尝试请求 fake 地址，直接使用配置为空的服务。
      final badOps = AdminOpsService(baseUrl: '', apiKey: '');
      await tester.pumpWidget(MaterialApp(home: AdminWeeklyReportPage(ops: badOps)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('weekly-error')), findsOneWidget);
      expect(find.byKey(const ValueKey('weekly-retry')), findsOneWidget);
      expect(ops.weeklyList.reports, isEmpty);
    });
  });

  group('服务端备份状态卡片', () {
    testWidgets('成员：仅提示需管理员查看，不显示失败', (tester) async {
      _surface(tester);
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: ServerBackupStatusCard(isAdmin: false, configured: true)),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('server_backup_member_notice')), findsOneWidget);
      expect(find.textContaining('服务端备份状态需管理员查看'), findsOneWidget);
      expect(find.byKey(const ValueKey('server_backup_error')), findsNothing);
    });

    testWidgets('管理员：展示有效保留份数/来源、目录、最近校验、下次计划与时区；失败可重试', (tester) async {
      _surface(tester);
      var fail = false;
      Future<ServerBackupStatus> loader() async {
        if (fail) throw AdminOpsApiException(404, '旧版服务端');
        return const ServerBackupStatus(
          timezone: 'Asia/Shanghai',
          schedule: '0 3 * * *',
          nextRunLocal: '2026-12-22 03:00',
          effectiveKeep: 14,
          keepSource: 'env',
          backupDir: '/data/backups',
          count: 9,
          lastBackup: ServerBackupInfo(
            name: '2026-12-21T030000Z',
            createdAt: '2026-12-21T03:00:00Z',
            verified: true,
            sizeBytes: 4096,
          ),
        );
      }

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ServerBackupStatusCard(isAdmin: true, configured: true, loader: loader)),
      ));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('server_backup_keep'))).data,
        contains('14 份（来源：环境变量）'),
      );
      expect(tester.widget<Text>(find.byKey(const ValueKey('server_backup_dir'))).data, '/data/backups');
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('server_backup_last'))).data,
        contains('2026-12-21T030000Z'),
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('server_backup_next'))).data,
        contains('Asia/Shanghai'),
      );
      expect(tester.widget<Text>(find.byKey(const ValueKey('server_backup_count'))).data, '9 份 · 计划 0 3 * * *');

      fail = true;
      await tester.tap(find.byKey(const ValueKey('server_backup_refresh')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('server_backup_error')), findsOneWidget);
      expect(find.textContaining('暂不可用'), findsOneWidget);
      expect(find.byKey(const ValueKey('server_backup_retry')), findsOneWidget);
    });

    testWidgets('健康中心：成员看到服务端备份状态提示；管理员注入 loader 后显示状态', (tester) async {
      _surface(tester);
      final memberState = _FakeState();
      addTearDown(memberState.dispose);
      await tester.pumpWidget(MaterialApp(
        home: HealthCenterPage(
          state: memberState,
          backupLoader: () async => const [],
          notificationPermissionLoader: () async => true,
          usagePermissionLoader: () async => true,
          now: DateTime(2026, 12, 21, 12),
        ),
      ));
      await tester.pumpAndSettle();
      final notice = find.byKey(const ValueKey('server_backup_member_notice'));
      await tester.scrollUntilVisible(notice, 250, scrollable: find.byType(Scrollable).first);
      expect(notice, findsOneWidget);

      final adminState = _FakeState(admin: true);
      addTearDown(adminState.dispose);
      await tester.pumpWidget(MaterialApp(
        home: HealthCenterPage(
          state: adminState,
          backupLoader: () async => const [],
          notificationPermissionLoader: () async => true,
          usagePermissionLoader: () async => true,
          now: DateTime(2026, 12, 21, 12),
          backupStatusLoader: () async => const ServerBackupStatus(
            effectiveKeep: 7,
            keepSource: 'default',
            backupDir: '/srv/backups',
            count: 2,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final keep = find.byKey(const ValueKey('server_backup_keep'));
      await tester.scrollUntilVisible(keep, 250, scrollable: find.byType(Scrollable).first);
      expect(tester.widget<Text>(keep).data, contains('7 份（来源：新实例默认 7）'));
    });
  });

  group('管理员控制台：治理 Tab 与功能实验范围', () {
    testWidgets('治理 Tab：提权面板、快捷入口、服务端诊断摘要、实验范围保存与停用提示', (tester) async {
      _surface(tester, const Size(560, 3000));
      final ops = _FakeOps()
        ..experiments = <FeatureExperiment>[
          const FeatureExperiment(id: 'sources.fetch', scope: 'off'),
          const FeatureExperiment(id: 'unknown.feature', label: '未知实验', scope: 'family'),
        ];
      final adminService = _FakeAdminService();
      final state = _FakeState(admin: true);
      addTearDown(state.dispose);
      final store = AdminElevationStore();
      addTearDown(store.clear);
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(
          state: state,
          service: adminService,
          opsService: ops,
          elevationStore: store,
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('admin-tab-governance')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('admin-tab-governance')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('admin-governance-tab')), findsOneWidget);
      expect(find.byKey(const ValueKey('elevation_panel')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-open-audit')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-open-diagnostics')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-open-weekly')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-open-inbox')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-ops-summary-text')), findsOneWidget);
      expect(find.textContaining('版本 1.6.0'), findsOneWidget);

      expect(find.textContaining('停用仅暂停新定时任务与外部调用'), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-experiment-sources.fetch')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-experiment-unknown.feature')), findsOneWidget);
      expect(find.textContaining('未知实验'), findsOneWidget);

      // 展开 sources.fetch，修改 → 全家（服务端 scope=family）并保存。
      await tester.tap(find.byKey(const ValueKey('experiment-sources.fetch-toggle')));
      await tester.pumpAndSettle();
      // 无变更时保存按钮禁用
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('experiment-sources.fetch-save'))).onPressed,
        isNull,
      );
      await tester.tap(find.byKey(const ValueKey('experiment-sources.fetch-scope-family')));
      await tester.pumpAndSettle();
      ops.experiments = <FeatureExperiment>[
        const FeatureExperiment(id: 'sources.fetch', scope: 'family', effectiveEnabled: true),
        const FeatureExperiment(id: 'unknown.feature', label: '未知实验', scope: 'family', effectiveEnabled: true),
      ];
      await tester.tap(find.byKey(const ValueKey('experiment-sources.fetch-save')));
      await tester.pumpAndSettle();
      expect(ops.experimentUpdateCalls.length, 1);
      expect(ops.experimentUpdateCalls.single['id'], 'sources.fetch');
      expect(ops.experimentUpdateCalls.single['scope'], 'family');
      expect(ops.experimentUpdateCalls.single['memberIds'], isEmpty);
      expect(find.textContaining('当前生效：全家'), findsWidgets);

      // 四档实验范围 chips 使用服务端枚举值 off/self/selected/family。
      expect(find.byKey(const ValueKey('experiment-sources.fetch-scope-off')), findsOneWidget);
      expect(find.byKey(const ValueKey('experiment-sources.fetch-scope-self')), findsOneWidget);
      expect(find.byKey(const ValueKey('experiment-sources.fetch-scope-selected')), findsOneWidget);
      expect(find.byKey(const ValueKey('experiment-sources.fetch-scope-family')), findsOneWidget);

      // 展开 unknown.feature：指定成员（selected）但未勾选 → 保存按钮禁用；勾选成员后保存。
      await tester.tap(find.byKey(const ValueKey('experiment-unknown.feature-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('experiment-unknown.feature-scope-selected')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('experiment-unknown.feature-member-m2')), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byKey(const ValueKey('experiment-unknown.feature-save'))).onPressed,
        isNull,
        reason: '未勾选成员保存按钮禁用',
      );
      await tester.tap(find.byKey(const ValueKey('experiment-unknown.feature-member-m2')));
      await tester.pumpAndSettle();
      expect(find.textContaining('待保存 · 1 人'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('experiment-unknown.feature-save')));
      await tester.pumpAndSettle();
      expect(ops.experimentUpdateCalls.length, 2);
      expect(ops.experimentUpdateCalls.last['scope'], 'selected');
      expect(ops.experimentUpdateCalls.last['memberIds'], ['m2']);
    });

    testWidgets('T20 治理 Tab：5 项写入默认关闭优先显示、存量折叠、保存后回读并保留其他草稿', (tester) async {
      _surface(tester, const Size(560, 3000));
      final ops = _FakeOps()
        ..experiments = <FeatureExperiment>[
          const FeatureExperiment(
            id: 'import.commit',
            configured: false,
            defaultEnabled: false,
            scope: 'off',
            effectiveEnabled: false,
          ),
          const FeatureExperiment(
            id: 'purchase_flow.write',
            configured: false,
            defaultEnabled: false,
            scope: 'off',
            effectiveEnabled: false,
          ),
          const FeatureExperiment(
            id: 'sources.fetch',
            configured: false,
            defaultEnabled: true,
            scope: 'family',
            effectiveEnabled: true,
          ),
        ];
      final state = _FakeState(admin: true);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(
          state: state,
          service: _FakeAdminService(),
          opsService: ops,
          elevationStore: AdminElevationStore(),
          initialTabIndex: 4,
        ),
      ));
      await tester.pumpAndSettle();

      // 5 项写入优先展示，显示“默认关闭　我不可用”；存量折叠
      expect(find.byKey(const ValueKey('admin-experiment-import.commit')), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('experiment-import.commit-status'))).data,
        '默认关闭　我不可用',
      );
      expect(find.byKey(const ValueKey('admin-experiments-legacy-toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey('admin-experiment-sources.fetch')), findsNothing);

      // 展开存量能力
      await tester.tap(find.byKey(const ValueKey('admin-experiments-legacy-toggle')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('admin-experiment-sources.fetch')), findsOneWidget);

      // 同时编辑两张卡片：保存第一张时保留第二张未保存草稿
      await tester.tap(find.byKey(const ValueKey('experiment-import.commit-toggle')));
      await tester.tap(find.byKey(const ValueKey('experiment-purchase_flow.write-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('experiment-purchase_flow.write-scope-self')));
      await tester.tap(find.byKey(const ValueKey('experiment-import.commit-scope-self')));
      await tester.pumpAndSettle();

      ops.experiments = <FeatureExperiment>[
        const FeatureExperiment(
          id: 'import.commit',
          configured: true,
          defaultEnabled: false,
          scope: 'self',
          updatedBy: 'm-admin',
          effectiveEnabled: true,
        ),
        const FeatureExperiment(
          id: 'purchase_flow.write',
          configured: false,
          defaultEnabled: false,
          scope: 'off',
          effectiveEnabled: false,
        ),
        const FeatureExperiment(
          id: 'sources.fetch',
          configured: false,
          defaultEnabled: true,
          scope: 'family',
          effectiveEnabled: true,
        ),
      ];
      await tester.tap(find.byKey(const ValueKey('experiment-import.commit-save')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('experiment-import.commit-status'))).data,
        '仅设置者　我可用',
      );
      // 第二张卡片的草稿仍保留“待保存”
      expect(find.byKey(const ValueKey('experiment-purchase_flow.write-pending')), findsOneWidget);
    });

    testWidgets('治理 Tab：诊断接口旧版 404 时回退本机已知摘要；实验接口失败提示', (tester) async {
      _surface(tester, const Size(560, 3000));
      final ops = _FakeOps()..failDiagnostics = true;
      final state = _FakeState(admin: true);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        home: AdminConsolePage(
          state: state,
          service: _FakeAdminService(),
          opsService: ops,
          elevationStore: AdminElevationStore(),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('admin-tab-governance')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('admin-ops-fallback')), findsOneWidget);
      expect(find.textContaining('服务端诊断接口不可用'), findsOneWidget);
      // 实验列表为空 → 空态提示。
      expect(find.byKey(const ValueKey('admin-experiments-empty')), findsOneWidget);
    });
  });

  group('入口与搜索', () {
    testWidgets('ProfilePage 顶栏「家庭意见箱」入口进入意见箱页', (tester) async {
      _surface(tester, const Size(420, 900));
      final state = _FakeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('profile_v23_feedback_inbox')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('profile_v23_feedback_inbox')));
      await tester.pumpAndSettle();
      expect(find.text('家庭意见箱'), findsOneWidget);
      // 默认服务（SharedPreferences 无服务器地址）→ 显示可读错误而非崩溃/网络请求。
      expect(find.byKey(const ValueKey('inbox-error')), findsOneWidget);
    });

    test('设置搜索按角色区分治理条目：普通成员仅见家庭意见箱，管理员可见提权/周报/功能实验', () {
      final memberState = _FakeState(admin: false);
      addTearDown(memberState.dispose);
      final memberTitles = buildSettingsSearchEntries(memberState).map((e) => e.title).toList();
      expect(memberTitles, contains('家庭意见箱'));
      expect(memberTitles, isNot(contains('管理员提权与审计')));
      expect(memberTitles, isNot(contains('每周维护报告')));
      expect(memberTitles, isNot(contains('功能实验范围')));

      final adminState = _FakeState(admin: true);
      addTearDown(adminState.dispose);
      final entries = buildSettingsSearchEntries(adminState);
      expect(entries.length, greaterThanOrEqualTo(36));
      final titles = entries.map((e) => e.title).toList();
      final first = titles.indexOf('管理员提权与审计');
      expect(first, greaterThanOrEqualTo(0));
      expect(titles.indexOf('家庭意见箱'), first + 1);
      expect(titles.indexOf('每周维护报告'), first + 2);
      expect(titles.indexOf('功能实验范围'), first + 3);
      expect(entries.where((e) => e.matches('提权')).map((e) => e.title), contains('管理员提权与审计'));
      expect(entries.where((e) => e.matches('审计')).map((e) => e.title), contains('管理员提权与审计'));
      expect(entries.where((e) => e.matches('意见箱')).map((e) => e.title), contains('家庭意见箱'));
      expect(entries.where((e) => e.matches('周报')).map((e) => e.title), contains('每周维护报告'));
      expect(entries.where((e) => e.matches('功能实验')).map((e) => e.title), contains('功能实验范围'));
    });
  });
}
