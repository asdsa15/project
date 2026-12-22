// v2.3 §10.4 家庭与中年验收：
//  - 车辆违章手动登记（source=manual + 明确记录时间 + 无授权源说明）；
//  - 到期交接（提醒进入「需要留意」+ 交接清单 + 租房卡片登记交接）；
//  - 订阅联动（记一笔续费调用既有公共方法、订阅提醒、交接入口）；
//  - 保单与附件权限回归（保单页不渲染/不请求附件内容）；
//  - 功能目录与生活规划入口。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/life_planner/handover_notes_page.dart';
import 'package:lifeos_app/pages/life_planner/insurance_policies_page.dart';
import 'package:lifeos_app/pages/life_planner/rental_contracts_page.dart';
import 'package:lifeos_app/pages/life_planner/subscriptions_page.dart';
import 'package:lifeos_app/pages/life_planner/vehicles_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/life_planner_service.dart';
import 'package:lifeos_app/services/population_store.dart';
import 'package:lifeos_app/utils/feature_catalog.dart';
import 'package:lifeos_app/utils/population_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FamilyFakeState extends AppState {
  _FamilyFakeState({String memberId = 'famA', bool configured = false}) {
    serverUrl = configured ? 'http://127.0.0.1:9' : '';
    apiKey = configured ? 'test-key' : '';
    currentMember = <String, dynamic>{
      'id': memberId,
      'name': '我',
      'role': 'member',
    };
  }

  final List<Map<String, dynamic>> renewed = <Map<String, dynamic>>[];

  @override
  Future<bool> renewSubscriptionToLedger(Map<String, dynamic> sub) async {
    renewed.add(Map<String, dynamic>.from(sub));
    return true;
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> deleteItem(String resource, String id) async {}
}

void _tallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(500, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LifePlannerService.resetDebugHooks();
  });

  tearDown(LifePlannerService.resetDebugHooks);

  group('车辆违章手动登记', () {
    test('手工记录来源、记录时间标签与未处理提醒', () {
      final row = <String, dynamic>{
        'id': 'v1',
        'vehicle_id': 'car1',
        'source': kViolationSourceManual,
        'occurred_at': '2026-12-20T08:30:00',
        'location': '人民路',
        'reason': '违停',
        'points': 2,
        'fine': 100.0,
        'handled': false,
        'recorded_at': '2026-12-21T10:30:00',
      };
      expect(row['source'], 'manual');
      expect(manualViolationRecordedLabel(row), '手工记录 · 记录于 2026-12-21 10:30');
      expect(manualViolationRecordedLabel(<String, dynamic>{}), '手工记录 · 记录时间未填');
      expect(violationHandledLabel(row), '未处理');
      expect(violationSummary(row), contains('罚款 ¥100'));
      expect(violationSummary(row), contains('扣 2 分'));

      final hints = buildPopulationHints(
        now: DateTime(2026, 12, 21),
        vehicleViolations: <Map<String, dynamic>>[row],
      );
      expect(
        hints.any(
          (h) =>
              h.kind == 'violation' &&
              h.text.contains('未配置授权查询源') &&
              h.text.contains('未处理'),
        ),
        isTrue,
      );
      final done = <String, dynamic>{...row, 'handled': true};
      expect(violationHandledLabel(done), '已处理');
      expect(
        buildPopulationHints(
          now: DateTime(2026, 12, 21),
          vehicleViolations: <Map<String, dynamic>>[done],
        ).any((h) => h.kind == 'violation'),
        isFalse,
      );
    });

    testWidgets('车辆页展示手工违章、记录时间与无授权源说明，并可切换已处理', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('vehicles'): jsonEncode(
          <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'v1',
              'name': '小汽车',
              'plate_no': '川A12345',
            },
          ],
        ),
      });
      final s = _FamilyFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await store.add(
        PopulationStore.collectionVehicleViolations,
        <String, dynamic>{
          'vehicle_id': 'v1',
          'vehicle_name': '小汽车',
          'plate_no': '川A12345',
          'occurred_at': '2026-12-20T08:30:00',
          'location': '人民路',
          'reason': '违停',
          'points': 2,
          'fine': 100.0,
          'handled': false,
          'source': kViolationSourceManual,
          'recorded_at': '2026-12-21T10:30:00',
        },
      );
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(
        MaterialApp(home: VehiclesPage(state: s, service: svc, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('vehicle-card-v1')), findsOneWidget);
      expect(find.byKey(const ValueKey('vehicle-12123-v1')), findsOneWidget);
      expect(find.byKey(const ValueKey('vehicle-violation-add-v1')), findsOneWidget);
      final vid = store
          .items(PopulationStore.collectionVehicleViolations)
          .single['id']
          .toString();
      final recorded = tester.widget<Text>(
        find.byKey(ValueKey('vehicle-violation-recorded-$vid')),
      );
      expect(recorded.data, '手工记录 · 记录于 2026-12-21 10:30');
      expect(find.textContaining('罚款 ¥100'), findsOneWidget);
      expect(find.text('未处理'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(ValueKey('vehicle-violation-toggle-$vid')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('vehicle-violation-toggle-$vid')));
      await tester.pumpAndSettle();
      expect(
        violationHandled(
          store.byId(PopulationStore.collectionVehicleViolations, vid)!,
        ),
        isTrue,
      );
      expect(find.text('已处理'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('到期交接', () {
    test('临期/到期判断、交接清单与「需要留意」', () {
      final now = DateTime(2026, 12, 21);
      final row = <String, dynamic>{
        'id': 'h1',
        'title': '房租合同到期交接',
        'target_type': kHandoverTypeRental,
        'due_date': '2026-12-30',
        'assignee': '妈妈',
        'contact': '13800000000',
        'document_location': '书房抽屉',
        'notes': '钥匙两把',
        'completed': false,
      };
      expect(handoverDaysLeft(row, now), 9);
      expect(handoverIsDue(row, now), isTrue);
      expect(handoverDueLabel(row, now), '9 天后到期');
      expect(handoverChecklistSummary(row), contains('交接给 妈妈'));
      expect(handoverChecklistSummary(row), contains('资料位置 书房抽屉'));

      final hints = buildPopulationHints(
        now: now,
        handoverNotes: <Map<String, dynamic>>[row],
      );
      expect(
        hints.any(
          (h) =>
              h.kind == 'handover' &&
              h.text.contains('房租合同到期交接') &&
              h.text.contains('资料位置 书房抽屉'),
        ),
        isTrue,
      );
      expect(handoverIsDue(<String, dynamic>{...row, 'completed': true}, now), isFalse);
      expect(handoverIsDue(<String, dynamic>{...row, 'due_date': '2027-02-01'}, now), isFalse);
      expect(
        handoverIsDue(<String, dynamic>{...row, 'due_date': '2026-12-10'}, now),
        isTrue,
      );
      expect(
        handoverDueLabel(<String, dynamic>{...row, 'due_date': '2026-12-10'}, now),
        '已到期 11 天',
      );
    });

    testWidgets('到期交接页：展示到期/清单并标记完成', (tester) async {
      _tallViewport(tester);
      final s = _FamilyFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      final due = popYmd(DateTime.now().add(const Duration(days: 5)));
      await store.add(PopulationStore.collectionHandoverNotes, <String, dynamic>{
        'title': '保单到期交接',
        'target_type': kHandoverTypeInsurance,
        'due_date': due,
        'assignee': '爸爸',
        'contact': '13900000000',
        'document_location': '保险柜',
        'notes': '身份证复印件',
        'completed': false,
      });
      await tester.pumpWidget(
        MaterialApp(home: HandoverNotesPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('handover-notes-page')), findsOneWidget);
      expect(find.text('保单到期交接'), findsOneWidget);
      expect(find.text('5 天后到期'), findsOneWidget);
      expect(find.textContaining('交接给 爸爸'), findsOneWidget);
      final id = store.items(PopulationStore.collectionHandoverNotes).single['id']
          .toString();
      await tester.tap(find.byKey(ValueKey('handover-toggle-$id')));
      await tester.pumpAndSettle();
      expect(
        handoverCompleted(
          store.byId(PopulationStore.collectionHandoverNotes, id)!,
        ),
        isTrue,
      );
      expect(find.text('已完成'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('租房合同卡片「交接给家人」保存到本机并显示状态', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('rental-contracts'): jsonEncode(
          <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'r1',
              'title': '一号公寓',
              'end_date': popYmd(DateTime.now().add(const Duration(days: 10))),
              'deposit_amount': 3000,
              'deposit_status': 'paid',
            },
          ],
        ),
      });
      final s = _FamilyFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: RentalContractsPage(state: s, service: svc, store: store),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('rental-handover-r1')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('handover-form-assignee')),
        '妈妈',
      );
      await tester.enterText(
        find.byKey(const ValueKey('handover-form-contact')),
        '13800000000',
      );
      await tester.enterText(
        find.byKey(const ValueKey('handover-form-doc-location')),
        '书房抽屉',
      );
      await tester.tap(find.byKey(const ValueKey('handover-form-save')));
      await tester.pumpAndSettle();
      final notes = store.items(PopulationStore.collectionHandoverNotes);
      expect(notes, hasLength(1));
      expect(notes.single['target_type'], kHandoverTypeRental);
      expect(notes.single['target_id'], 'r1');
      expect(notes.single['assignee'], '妈妈');
      expect((notes.single['due_date'] ?? '').toString(), isNotEmpty);
      expect(
        find.byKey(const ValueKey('rental-handover-status-r1')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('订阅联动', () {
    testWidgets('订阅页：记一笔续费调用公共方法并保留交接入口', (tester) async {
      _tallViewport(tester);
      final s = _FamilyFakeState(configured: true);
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      s.subscriptions = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'sub1',
          'name': '视频会员',
          'amount': 25,
          'billing_cycle': 'monthly',
          'next_billing_date': popYmd(DateTime.now().add(const Duration(days: 10))),
          'is_active': 1,
          'auto_renew': 1,
        },
      ];
      await tester.pumpWidget(
        MaterialApp(home: SubscriptionsPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('subscription-card-sub1')), findsOneWidget);
      expect(find.text('记一笔续费'), findsOneWidget);
      expect(find.byKey(const ValueKey('subscription-handover-sub1')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('subscription-renew-sub1')));
      await tester.pumpAndSettle();
      expect(s.renewed, hasLength(1));
      expect(s.renewed.single['id'], 'sub1');
      expect(tester.takeException(), isNull);
    });

    test('订阅到期提醒仍通过既有 proactiveHints 进入「需要留意」', () {
      final now = DateTime(2026, 12, 21, 9);
      final hints = LifePlannerService.proactiveHints(
        now: now,
        subscriptions: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'sub1',
            'name': '视频会员',
            'amount': 25,
            'billing_cycle': 'monthly',
            'next_billing_date': '2026-12-22',
            'is_active': 1,
          },
        ],
      );
      expect(
        hints.any(
          (h) => h.kind == 'subscription' && h.text.contains('1 天后将扣费'),
        ),
        isTrue,
      );
    });
  });

  testWidgets('保单与附件权限回归：保单页不渲染/不请求附件内容', (tester) async {
    _tallViewport(tester);
    SharedPreferences.setMockInitialValues(<String, Object>{
      LifePlannerService.cacheKeyFor('insurance-policies'): jsonEncode(
        <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'i1',
            'name': '重疾险',
            'annual_premium': 3000,
            'expiry_date': popYmd(DateTime.now().add(const Duration(days: 100))),
            'renew_remind_days': 30,
            'notes': '仅显示备注',
            'attachments': <Map<String, dynamic>>[
              <String, dynamic>{
                'name': 'secret-policy.pdf',
                'url': 'https://example.com/secret-policy.pdf',
              },
            ],
          },
        ],
      ),
    });
    final s = _FamilyFakeState();
    addTearDown(s.dispose);
    final svc = LifePlannerService(s);
    addTearDown(svc.dispose);
    await tester.pumpWidget(
      MaterialApp(home: InsurancePoliciesPage(state: s, service: svc)),
    );
    await tester.pumpAndSettle();
    expect(find.text('重疾险'), findsWidgets);
    expect(find.textContaining('secret-policy.pdf'), findsNothing);
    expect(find.textContaining('example.com/secret'), findsNothing);
    expect(find.textContaining('查看附件'), findsNothing);
    expect(find.textContaining('下载附件'), findsNothing);
    expect(find.textContaining('打开附件'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('功能目录：工作/家庭新增条目带角色、前置条件与关键词', () {
    final wr = FeatureCatalog.byKey('work_reminders');
    expect(wr, isNotNull);
    expect(wr!.label, '工作与提醒');
    expect(wr.appliesTo(FeatureRoles.work), isTrue);
    expect(wr.appliesTo(FeatureRoles.shift), isTrue);
    expect(wr.appliesTo(FeatureRoles.family), isTrue);
    expect(wr.keywords, contains('发薪日'));
    expect(wr.keywords, contains('限行'));
    expect(wr.requirement, contains('手工'));
    expect(wr.requirement, contains('非实时'));

    final vv = FeatureCatalog.byKey('vehicle_violations');
    expect(vv, isNotNull);
    expect(vv!.label, '违章登记');
    expect(vv.appliesTo(FeatureRoles.family), isTrue);
    expect(vv.requirement, contains('手工'));
    expect(vv.keywords, contains('违章'));

    final ho = FeatureCatalog.byKey('handover_notes');
    expect(ho, isNotNull);
    expect(ho!.label, '到期交接');
    expect(ho.appliesTo(FeatureRoles.family), isTrue);
    expect(ho.appliesTo(FeatureRoles.personal), isTrue);
    expect(ho.keywords, contains('交接'));

    final lifePlan = FeatureCatalog.byLabel('生活规划');
    expect(lifePlan, isNotNull);
    expect(lifePlan!.keywords, contains('错题本'));
    expect(lifePlan.keywords, contains('发薪日'));
  });
}
