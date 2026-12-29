// T21 & T23–T26 综合自动回归测试（对照 LifeOS 优化总方案 2026-12-29）：
//  - T21：离线账单队列按账号分区隔离、旧无归属队列封存、分批部分失败保留失败行、超时标待核对不整队误清；
//  - T23：功能地图直接打开目标页且不递归打开自身、切模式先确认、AI 助手设置无回调直达 LlmAdminPage、侧栏无回调直达搜索/扫描；
//  - T24：生活规划加载失败不宣称无事、提醒点击直达、家庭责任区待办/交接可点击直达；
//  - T25：采购共享面板首次失败不宣称未共享、403 feature_disabled 清晰提示。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/family_plan/family_responsibility_section.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_repository.dart'
    show PurchaseFlowFailure;
import 'package:lifeos_app/features/purchase_flow/purchase_run_share_api.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_run_share_panel.dart';
import 'package:lifeos_app/pages/feature_map_page.dart';
import 'package:lifeos_app/pages/global_search_page.dart';
import 'package:lifeos_app/pages/life_planner/life_planner_page.dart';
import 'package:lifeos_app/pages/llm_admin_page.dart';
import 'package:lifeos_app/pages/settings/ai_assistant_settings_page.dart';
import 'package:lifeos_app/pages/universal_scan_page.dart';
import 'package:lifeos_app/services/account_scope.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/life_planner_service.dart';
import 'package:lifeos_app/services/population_store.dart';
import 'package:lifeos_app/utils/bill_import_preview.dart';
import 'package:lifeos_app/widgets/app_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeApiClient extends LifeOsApiClient {
  _FakeApiClient({
    required this.onImport,
    this.onPreview,
  }) : super(baseUrl: 'http://fake.local', apiKey: 'k');

  final Future<Map<String, dynamic>> Function(String csv) onImport;
  final Future<Map<String, dynamic>> Function(String csv)? onPreview;

  @override
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) => onImport(csv);

  @override
  Future<Map<String, dynamic>> previewTransactionsCsv(String csv) {
    if (onPreview != null) return onPreview!(csv);
    return Future<Map<String, dynamic>>.value(const <String, dynamic>{});
  }
}

class _OfflineBillTestState extends AppState {
  _OfflineBillTestState({
    required String memberId,
    String instanceId = 'inst-1',
    String url = 'http://srv-a.local',
    this.apiOverride,
  }) {
    serverUrl = url;
    apiKey = 'key-$memberId';
    currentMember = <String, dynamic>{
      'id': memberId,
      'name': memberId,
      'role': 'member',
    };
    final identity = ConfirmedIdentity(
      baseUrl: AccountScope.normalizeServerUrl(url),
      memberId: memberId,
      instanceId: instanceId,
    );
    confirmedIdentity = identity;
    accountScopeKey = identity.scopeKey;
    serverInstance = instanceId;
  }

  LifeOsApiClient? apiOverride;

  @override
  LifeOsApiClient get client => apiOverride ?? super.client;

  void switchConfirmed({
    required String memberId,
    String instanceId = 'inst-1',
    String url = 'http://srv-a.local',
  }) {
    serverUrl = url;
    apiKey = 'key-$memberId';
    currentMember = <String, dynamic>{
      'id': memberId,
      'name': memberId,
      'role': 'member',
    };
    final identity = ConfirmedIdentity(
      baseUrl: AccountScope.normalizeServerUrl(url),
      memberId: memberId,
      instanceId: instanceId,
    );
    confirmedIdentity = identity;
    accountScopeKey = identity.scopeKey;
    serverInstance = instanceId;
    pendingOfflineBillImportCount = 0;
    offlineBillImportSummary = const OfflineBillImportSummary();
    notifyListeners();
  }
}

class _FakeShareApi extends PurchaseRunShareApi {
  _FakeShareApi(super.state);

  Object? listError;
  Object? shareError;
  List<PurchaseRunShare> shares = const <PurchaseRunShare>[];

  @override
  Future<PurchaseRunShareResult> listShares(String runId) async {
    if (listError != null) throw listError!;
    return PurchaseRunShareResult(runId: runId, shares: shares);
  }

  @override
  Future<PurchaseRunShareResult> shareWithFamily(
    String runId, {
    String? expiresAt,
  }) async {
    if (shareError != null) throw shareError!;
    shares = <PurchaseRunShare>[
      PurchaseRunShare(
        shareId: 'sh-1',
        runId: runId,
        scope: 'family',
        status: 'active',
        active: true,
      ),
    ];
    return PurchaseRunShareResult(runId: runId, shares: shares);
  }
}

const String _sampleCsv =
    '交易时间,交易分类,交易对方,商品说明,收/支,金额(元)\n'
    '2026-12-28 12:00:00,餐饮,小店A,午餐,支出,25.00\n'
    '2026-12-28 18:00:00,餐饮,小店B,晚餐,支出,30.00';

void _tall(WidgetTester tester, [Size size = const Size(480, 1400)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LifePlannerService.resetDebugHooks();
  });

  tearDown(LifePlannerService.resetDebugHooks);

  group('T21 · 离线账单分区与部分失败保护', () {
    test('甲离线暂存后切乙或切另一实例同编号成员不可见；旧无归属全局队列隔离不自动上传', () async {
      // 预置旧版无归属全局队列
      SharedPreferences.setMockInitialValues(<String, Object>{
        'offline_bill_import_queue_v1': jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'legacy-1',
            'row_count': 2,
            'csv': _sampleCsv,
          },
        ]),
      });

      final uploadedCsvs = <String>[];
      final fakeApi = _FakeApiClient(
        onImport: (csv) async {
          uploadedCsvs.add(csv);
          return <String, dynamic>{'imported': 2, 'skipped': 0, 'errors': <dynamic>[]};
        },
      );

      final s = _OfflineBillTestState(memberId: 'mA', instanceId: 'inst-1', apiOverride: fakeApi);
      addTearDown(s.dispose);

      // 发现旧全局队列但不自动计入甲的待上传
      expect(await s.loadOfflineBillImportCount(), 0);
      expect(s.offlineBillImportSummary.hasLegacyUnowned, isTrue);

      // AccountScope.discoverLegacyAccountKeys 包含 offline_bill_import_queue_v1
      final prefs = await SharedPreferences.getInstance();
      expect(
        AccountScope.discoverLegacyAccountKeys(prefs),
        contains('offline_bill_import_queue_v1'),
      );

      // 甲离线暂存 2 条
      final preview = buildBillImportPreview(_sampleCsv);
      await s.saveOfflineBillImport(importCsv: preview.importCsv, preview: preview);
      expect(s.pendingOfflineBillImportCount, 2);

      // 切乙：看不到甲的待上传，上传也不会代甲发请求
      s.switchConfirmed(memberId: 'mB', instanceId: 'inst-1');
      expect(await s.loadOfflineBillImportCount(), 0);
      await s.uploadPendingOfflineBillImports(refreshTransactions: false);
      expect(uploadedCsvs, isEmpty);

      // 切另一实例同编号成员 mA：同样看不到 inst-1 的待上传
      s.switchConfirmed(memberId: 'mA', instanceId: 'inst-2');
      expect(await s.loadOfflineBillImportCount(), 0);
      await s.uploadPendingOfflineBillImports(refreshTransactions: false);
      expect(uploadedCsvs, isEmpty);

      // 切回 inst-1 的 mA：原 2 条待上传完整保留
      s.switchConfirmed(memberId: 'mA', instanceId: 'inst-1');
      expect(await s.loadOfflineBillImportCount(), 2);
    });

    test('单行拒绝只保留失败行并清理已确认行；超时/网络异常标待核对不整队误清', () async {
      final preview = buildBillImportPreview(_sampleCsv);
      var callCount = 0;
      final fakeApi = _FakeApiClient(
        onImport: (csv) async {
          callCount++;
          if (callCount == 1) {
            // 第一行成功，第 3 行（第二条数据）被服务端拒绝
            return <String, dynamic>{
              'imported': 1,
              'skipped': 0,
              'errors': <Map<String, dynamic>>[
                <String, dynamic>{'row': 3, 'message': '金额异常'},
              ],
            };
          }
          throw Exception('SocketException: timeout');
        },
      );
      final s = _OfflineBillTestState(memberId: 'mA', apiOverride: fakeApi);
      addTearDown(s.dispose);

      await s.saveOfflineBillImport(importCsv: preview.importCsv, preview: preview);
      expect(s.pendingOfflineBillImportCount, 2);

      // 第一次上传：1 条成功、1 条失败 → 队列保留 1 条 failed，不整队清空
      final res = await s.uploadPendingOfflineBillImports(refreshTransactions: false);
      expect(res['imported'], 1);
      expect(s.offlineBillImportSummary.failedCount, 1);
      expect(s.offlineBillImportSummary.pendingCount, 0);
      expect(s.pendingOfflineBillImportCount, 1);

      // 第二次上传超时：标为 needs_check（待核对），不清空
      await expectLater(
        () => s.uploadPendingOfflineBillImports(refreshTransactions: false),
        throwsException,
      );
      expect(s.offlineBillImportSummary.needsCheckCount, 1);
      expect(s.pendingOfflineBillImportCount, 1);
    });
  });

  group('T23 · 入口可达与消除空架子', () {
    testWidgets('功能地图：满足条件显示「打开」、地图自身显示「当前页」不递归、切模式先确认', (tester) async {
      _tall(tester);
      final s = AppState()..sceneMode = 'personal';
      addTearDown(s.dispose);

      await tester.pumpWidget(MaterialApp(home: FeatureMapPage(state: s)));
      await tester.pumpAndSettle();

      // 通用功能显示「打开」按钮
      expect(find.byKey(const ValueKey('feature_map_open_travel_map')), findsOneWidget);

      // 搜索「功能地图」：自身显示「当前页」，不提供递归打开
      await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '功能地图');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('feature_map_current_feature_map')), findsOneWidget);
      expect(find.byKey(const ValueKey('feature_map_open_feature_map')), findsNothing);

      // 搜索学生专属功能：点击切换模式弹出确认框，取消不改模式
      await tester.enterText(find.byKey(const ValueKey('feature_map_search')), '课程资料库');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('feature_map_enable_course_materials')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('feature_map_switch_confirm')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('feature_map_switch_cancel')));
      await tester.pumpAndSettle();
      expect(s.sceneMode, 'personal');
    });

    testWidgets('AI 助手设置无回调时管理员点击模型管理直达 LlmAdminPage（无「即将开放」）', (tester) async {
      _tall(tester);
      final s = AppState()
        ..currentMember = <String, dynamic>{'id': 'm-admin', 'name': '管理员', 'role': 'admin'};
      addTearDown(s.dispose);

      await tester.pumpWidget(MaterialApp(home: AiAssistantSettingsPage(state: s)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('profile_v18_llm_admin')));
      await tester.pumpAndSettle();
      expect(find.byType(LlmAdminPage), findsOneWidget);
      expect(find.textContaining('即将开放'), findsNothing);
    });

    testWidgets('侧栏无回调时点击全局搜索与万能拍一拍直达真实页面（无「即将开放」）', (tester) async {
      _tall(tester);
      final s = AppState();
      addTearDown(s.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppDrawer(
              state: s,
              onOpenSettings: () {},
              onToggleTheme: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey(AppDrawerIds.globalSearch)));
      await tester.pumpAndSettle();
      expect(find.byType(GlobalSearchPage), findsOneWidget);
      expect(find.textContaining('即将开放'), findsNothing);

      Navigator.of(tester.element(find.byType(GlobalSearchPage))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey(AppDrawerIds.universalScan)));
      await tester.pumpAndSettle();
      expect(find.byType(UniversalScanPage), findsOneWidget);
      expect(find.textContaining('即将开放'), findsNothing);
    });
  });

  group('T24 · 提醒可处理与家庭责任区直达', () {
    testWidgets('生活规划：加载失败且无提醒时不宣称「暂无需要留意的事项」', (tester) async {
      _tall(tester);
      final s = AppState()
        ..serverUrl = 'http://127.0.0.1:9'
        ..apiKey = 'k';
      addTearDown(s.dispose);
      LifePlannerService.debugList = (_) async => throw Exception('offline');
      final svc = LifePlannerService(
        s,
        prefsLoader: () async => null,
      );
      addTearDown(svc.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        MaterialApp(home: LifePlannerPage(state: s, service: svc, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('life-planner-hints-load-error')), findsOneWidget);
      expect(find.byKey(const ValueKey('life-planner-hints-empty')), findsNothing);
    });

    testWidgets('家庭责任区：共享待办与交接行可点击直达回调', (tester) async {
      _tall(tester);
      final s = AppState()
        ..currentMember = <String, dynamic>{'id': 'm1', 'name': '小满'}
        ..familyMembers = <Map<String, dynamic>>[
          <String, dynamic>{'id': 'm1', 'name': '小满'},
        ]
        ..todos = <Map<String, dynamic>>[
          <String, dynamic>{'id': 't-1', 'title': '买垃圾袋', 'is_completed': 0},
        ]
        ..taskHandoffs = <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h-1',
            'title': '交水电费',
            'status': 'offered',
            'assignee_id': 'm1',
          },
        ];
      addTearDown(s.dispose);
      final openedTodos = <String>[];
      final openedHandoffs = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FamilyResponsibilitySection(
              state: s,
              onOpenTodo: openedTodos.add,
              onOpenHandoff: openedHandoffs.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('responsibility_details')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('responsibility_item_task:t-1')));
      await tester.tap(find.byKey(const ValueKey('responsibility_item_handoff:h-1')));
      await tester.pumpAndSettle();
      expect(openedTodos, <String>['t-1']);
      expect(openedHandoffs, <String>['h-1']);
    });
  });

  group('T25 · 采购共享面板状态区分与 403 反馈', () {
    testWidgets('首次读取失败不宣称「尚未共享给其他成员」，403 feature_disabled 清晰提示', (tester) async {
      _tall(tester);
      final s = AppState()
        ..currentMember = <String, dynamic>{'id': 'm1', 'name': '小满', 'role': 'member'};
      addTearDown(s.dispose);
      final api = _FakeShareApi(s)
        ..listError = const PurchaseFlowFailure(
          code: 'network_error',
          statusCode: 0,
          message: '网络不可达',
        );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PurchaseRunSharePanel(state: s, runId: 'run-1', api: api),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('run-share-active-summary'))).data,
        contains('未能确认共享范围'),
      );
      expect(find.text('尚未共享给其他成员'), findsNothing);

      // 恢复列表成功，但写入被 403 feature_disabled 拒绝
      api.listError = null;
      api.shareError = const PurchaseFlowFailure(
        code: 'feature_disabled',
        statusCode: 403,
        message: 'forbidden',
      );
      await tester.tap(find.byKey(const ValueKey('run-share-refresh')));
      await tester.pumpAndSettle();
      expect(find.text('尚未共享给其他成员'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('share-with-family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('run-share-error')), findsOneWidget);
      expect(find.textContaining('采购共享授权未对你开放'), findsOneWidget);
    });
  });
}
