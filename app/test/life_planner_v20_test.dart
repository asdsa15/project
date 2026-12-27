// v2.0 生活规划回归测试：
//  - LifePlannerService：缓存/离线/待同步合并/在线写失败回滚/删除回滚/可读错误；
//  - 各二级页 smoke：生活规划中心、五险一金、校园卡、租房、贷款计算器、车辆、保单、人情、
//    储蓄目标、行程导入、账单导入、预算周期、GPA 增强、考试节点；
//  - 入口接线：功能目录、设置搜索与「全部功能」搜索命中新功能关键词。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/life_planner/bill_import_page.dart';
import 'package:lifeos_app/pages/life_planner/budget_period_page.dart';
import 'package:lifeos_app/pages/life_planner/campus_cards_page.dart';
import 'package:lifeos_app/pages/life_planner/gifts_page.dart';
import 'package:lifeos_app/pages/life_planner/insurance_policies_page.dart';
import 'package:lifeos_app/pages/life_planner/life_planner_page.dart';
import 'package:lifeos_app/pages/life_planner/loans_page.dart';
import 'package:lifeos_app/pages/life_planner/rental_contracts_page.dart';
import 'package:lifeos_app/pages/life_planner/savings_goals_page.dart';
import 'package:lifeos_app/pages/life_planner/social_insurance_page.dart';
import 'package:lifeos_app/pages/life_planner/trip_import_page.dart';
import 'package:lifeos_app/pages/life_planner/vehicles_page.dart';
import 'package:lifeos_app/pages/personal_extras_page.dart';
import 'package:lifeos_app/pages/schedule_page.dart';
import 'package:lifeos_app/pages/settings/settings_search_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/life_planner_service.dart';
import 'package:lifeos_app/utils/feature_catalog.dart';
import 'package:lifeos_app/widgets/home/home_sheets.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _ymd(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

AppState _offlineState() {
  final s = AppState();
  s.serverUrl = '';
  s.apiKey = '';
  s.currentMember = <String, dynamic>{'id': 'me', 'name': '我', 'role': 'member'};
  return s;
}

class _FakeState extends AppState {
  _FakeState() {
    serverUrl = '';
    apiKey = '';
    currentMember = <String, dynamic>{'id': 'me', 'name': '我', 'role': 'member'};
  }

  final List<(String, Map<String, dynamic>)> upserts =
      <(String, Map<String, dynamic>)>[];
  final List<(String, String)> deletes = <(String, String)>[];
  final List<Map<String, dynamic>> gradesAdded = <Map<String, dynamic>>[];
  int syncAllCalls = 0;
  String? lastCsv;
  Map<String, dynamic> importResult = <String, dynamic>{
    'imported': 0,
    'skipped': 0,
    'errors': <dynamic>[],
  };

  @override
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    final copy = Map<String, dynamic>.from(row);
    if (resource == 'goals') {
      final i = goals.indexWhere((g) => g['id']?.toString() == copy['id']?.toString());
      if (i >= 0) {
        goals[i] = <String, dynamic>{...goals[i], ...copy};
      } else {
        goals = <Map<String, dynamic>>[copy, ...goals];
      }
    } else if (resource == 'budgets') {
      final i = budgets.indexWhere((b) => b['id']?.toString() == copy['id']?.toString());
      if (i >= 0) {
        budgets[i] = <String, dynamic>{...budgets[i], ...copy};
      } else {
        budgets = <Map<String, dynamic>>[copy, ...budgets];
      }
    } else if (resource == 'exams') {
      final i = exams.indexWhere((e) => e['id']?.toString() == copy['id']?.toString());
      if (i >= 0) {
        exams[i] = <String, dynamic>{...exams[i], ...copy};
      } else {
        exams = <Map<String, dynamic>>[copy, ...exams];
      }
    } else if (resource == 'trips') {
      trips = <Map<String, dynamic>>[...trips, copy];
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {
    deletes.add((resource, id));
    if (resource == 'goals') {
      goals = goals.where((g) => g['id']?.toString() != id).toList();
      notifyListeners();
    }
  }

  @override
  Future<void> addGrade({
    required String courseName,
    required double score,
    required double credit,
    String semester = '2026秋',
  }) async {
    final row = <String, dynamic>{
      'id': 'g-${gradesAdded.length + 1}',
      'course_name': courseName,
      'score': score,
      'credit': credit,
      'semester': semester,
    };
    gradesAdded.add(row);
    grades = <Map<String, dynamic>>[...grades, row];
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> importTransactionsCsv(
    String csv, {
    List<Map<String, dynamic>> associations = const <Map<String, dynamic>>[],
  }) async {
    lastCsv = csv;
    return <String, dynamic>{
      ...importResult,
      'errors': importResult['errors'] ?? <dynamic>[],
    };
  }

  @override
  Future<void> syncAll() async {
    syncAllCalls++;
  }
}

void _tallViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(500, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LifePlannerService.resetDebugHooks();
  });

  tearDown(() {
    LifePlannerService.resetDebugHooks();
  });

  group('LifePlannerService 缓存/离线/回滚', () {
    test('离线保存写入本地缓存与待同步标记，重启后从缓存恢复', () async {
      final s = _offlineState();
      addTearDown(s.dispose);
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);

      await svc.load(paths: const <String>['campus-cards']);
      expect(svc.items('campus-cards'), isEmpty);
      expect(svc.lastErrorOf('campus-cards'), isNull);

      final saved = await svc.save('campus-cards', <String, dynamic>{
        'name': '一食堂饭卡',
        'card_type': 'meal',
        'balance': 18.0,
        'warn_threshold': 20.0,
      });
      final id = saved['id'] as String;
      expect(id, startsWith('lp-campus-cards-'));
      expect(saved['owner_id'], 'me');
      expect(svc.items('campus-cards').single['name'], '一食堂饭卡');
      expect(svc.isPendingSync('campus-cards', id), isTrue);
      expect(svc.lastErrorOf('campus-cards'), isNull);

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(LifePlannerService.cacheKeyFor('campus-cards')),
        contains('一食堂饭卡'),
      );
      expect(
        prefs.getStringList(LifePlannerService.pendingUpsertKeyFor('campus-cards')),
        contains(id),
      );

      final svc2 = LifePlannerService(s);
      addTearDown(svc2.dispose);
      await svc2.load(paths: const <String>['campus-cards']);
      expect(svc2.items('campus-cards').single['id'], id);
      expect(svc2.isPendingSync('campus-cards', id), isTrue);
    });

    test('在线拉取与服务端合并：保留本地待同步行、丢弃服务端已删除行', () async {
      final s = _offlineState();
      addTearDown(s.dispose);
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      final saved = await svc.save('rental-contracts', <String, dynamic>{
        'id': 'r-pending',
        'title': '本地离线合同',
      });
      expect(saved['id'], 'r-pending');
      expect(svc.isPendingSync('rental-contracts', 'r-pending'), isTrue);

      s.apiKey = 'test-key';
      LifePlannerService.debugList = (path) async {
        if (path != 'rental-contracts') return <Map<String, dynamic>>[];
        return <Map<String, dynamic>>[
          <String, dynamic>{'id': 'r-server', 'title': '服务器合同'},
          <String, dynamic>{'id': 'r-pending', 'title': '服务器旧值'},
          <String, dynamic>{'id': 'r-deleted', 'title': '已删', 'deleted_at': '2026-12-01T00:00:00Z'},
        ];
      };
      await svc.load(force: true, paths: const <String>['rental-contracts']);
      final items = svc.items('rental-contracts');
      expect(items.map((e) => e['id']).toSet(), <String>{'r-server', 'r-pending'});
      expect(
        items.firstWhere((e) => e['id'] == 'r-pending')['title'],
        '本地离线合同',
      );
      expect(svc.isPendingSync('rental-contracts', 'r-pending'), isTrue);
      expect(svc.lastErrorOf('rental-contracts'), isNull);
    });

    test('在线写失败回滚本地并抛出可读错误；成功后合并服务端返回行', () async {
      final s = _offlineState();
      s.apiKey = 'test-key';
      addTearDown(s.dispose);
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);

      LifePlannerService.debugUpsert = (path, row) async {
        throw Exception('boom');
      };
      await expectLater(
        svc.save('vehicles', <String, dynamic>{'name': '小汽车'}),
        throwsA(
          isA<LifePlannerException>().having((e) => e.message, 'message', contains('boom')),
        ),
      );
      expect(svc.items('vehicles'), isEmpty);
      expect(svc.lastErrorOf('vehicles'), contains('boom'));

      // 编辑已有行失败：恢复旧值。
      LifePlannerService.debugList = (path) async => path == 'vehicles'
          ? <Map<String, dynamic>>[
              <String, dynamic>{'id': 'v1', 'name': '旧车', 'current_km': 1000},
            ]
          : <Map<String, dynamic>>[];
      await svc.load(force: true, paths: const <String>['vehicles']);
      expect(svc.items('vehicles').single['name'], '旧车');
      await expectLater(
        svc.save('vehicles', <String, dynamic>{'id': 'v1', 'name': '新车'}),
        throwsA(isA<LifePlannerException>()),
      );
      expect(svc.items('vehicles').single['name'], '旧车');

      // 成功：合并服务端返回字段、清除错误。
      LifePlannerService.debugUpsert = (path, row) async => <String, dynamic>{
            'row': <String, dynamic>{...row, 'updated_at': '2026-12-21T00:00:00Z'},
          };
      final ok = await svc.save('vehicles', <String, dynamic>{'id': 'v1', 'name': '新车'});
      expect(ok['updated_at'], '2026-12-21T00:00:00Z');
      expect(svc.items('vehicles').single['name'], '新车');
      expect(svc.lastErrorOf('vehicles'), isNull);
    });

    test('删除失败回滚；离线删除记录待删除标记并重启恢复', () async {
      final s = _offlineState();
      addTearDown(s.dispose);
      s.apiKey = 'test-key';
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      LifePlannerService.debugList = (path) async => path == 'loans'
          ? <Map<String, dynamic>>[
              <String, dynamic>{'id': 'l1', 'name': '房贷', 'principal': 1000000},
            ]
          : <Map<String, dynamic>>[];
      await svc.load(force: true, paths: const <String>['loans']);
      expect(svc.items('loans'), hasLength(1));

      LifePlannerService.debugDelete = (path, id) async {
        throw Exception('denied');
      };
      await expectLater(
        svc.delete('loans', 'l1'),
        throwsA(isA<LifePlannerException>().having((e) => e.message, 'message', contains('denied'))),
      );
      expect(svc.items('loans').single['id'], 'l1');
      expect(svc.lastErrorOf('loans'), contains('denied'));

      // 离线删除：本地移除 + 待删除标记持久化。
      LifePlannerService.debugDelete = null;
      LifePlannerService.debugList = null;
      final offline = _offlineState();
      addTearDown(offline.dispose);
      final svc2 = LifePlannerService(offline);
      addTearDown(svc2.dispose);
      await svc2.load(paths: const <String>['loans']);
      expect(svc2.items('loans').single['id'], 'l1');
      await svc2.delete('loans', 'l1');
      expect(svc2.items('loans'), isEmpty);
      expect(svc2.isPendingDelete('loans', 'l1'), isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getStringList(LifePlannerService.pendingDeleteKeyFor('loans')),
        contains('l1'),
      );
      final svc3 = LifePlannerService(offline);
      addTearDown(svc3.dispose);
      await svc3.load(paths: const <String>['loans']);
      expect(svc3.items('loans'), isEmpty);
      expect(svc3.isPendingDelete('loans', 'l1'), isTrue);
    });

    test('网络超时/断连映射为可读中文错误', () async {
      final s = _offlineState();
      s.apiKey = 'test-key';
      addTearDown(s.dispose);
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      LifePlannerService.debugUpsert = (path, row) async {
        throw Exception('Socket timeout');
      };
      await expectLater(
        svc.save('gift-records', <String, dynamic>{'counterparty': '张三', 'amount': 500}),
        throwsA(
          isA<LifePlannerException>().having((e) => e.message, 'message', '网络不可用，请稍后重试'),
        ),
      );
      expect(svc.items('gift-records'), isEmpty);
    });
  });

  group('生活规划页面 smoke', () {
    testWidgets('生活规划中心：顶部需要留意汇总 + 分组入口可进入二级页', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      s.transactions = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 't1',
          'type': 'expense',
          'amount': 100.0,
          'confirm_status': 'pending',
          'owner_id': 'me',
          'occurred_at': DateTime.now().toUtc().toIso8601String(),
        },
      ];
      LifePlannerService.debugList = (path) async {
        if (path == 'rental-contracts') {
          return <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'r1',
              'title': '一号公寓',
              'end_date': _ymd(DateTime.now().add(const Duration(days: 10))),
              'deposit_amount': 3000,
              'deposit_status': 'pending',
            },
          ];
        }
        if (path == 'insurance-policies') {
          return <Map<String, dynamic>>[
            <String, dynamic>{
              'id': 'i1',
              'name': '重疾险',
              'expiry_date': _ymd(DateTime.now().add(const Duration(days: 20))),
            },
          ];
        }
        return <Map<String, dynamic>>[];
      };
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: LifePlannerPage(state: s, service: svc)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('life-planner-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('life-planner-hints')), findsOneWidget);
      expect(find.text('需要留意'), findsOneWidget);
      expect(find.textContaining('笔账目待核对'), findsOneWidget);
      expect(find.textContaining('一号公寓'), findsOneWidget);
      expect(find.textContaining('重疾险'), findsOneWidget);
      for (final label in const <String>[
        '五险一金与个税',
        '预算周期',
        '账单导入向导',
        '贷款与家庭大额',
        '保单汇总',
        '储蓄目标',
        '人情往来',
      ]) {
        expect(find.text(label, skipOffstage: false), findsWidgets, reason: '缺少入口 $label');
      }
      await tester.tap(find.byKey(const ValueKey('life-planner-entry-social_insurance')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('social-insurance-page')), findsOneWidget);
    });

    testWidgets('五险一金与个税：明细/累计预扣/年度汇算/配置与缴纳记录', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('social-insurance'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'si1',
            'year_month': '2026-12',
            'item': '养老',
            'base_amount': 10000,
            'personal_amount': 800,
            'company_amount': 1600,
            'notes': '测试记录',
          },
        ]),
      });
      final s = _FakeState();
      addTearDown(s.dispose);
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: SocialInsurancePage(state: s, service: svc)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('social-insurance-page')), findsOneWidget);
      expect(find.text('五险一金明细'), findsOneWidget);
      expect(find.text('1–12 月累计预扣表'), findsOneWidget);
      expect(find.text('年度汇算'), findsOneWidget);
      expect(find.text('2026-12 · 养老'), findsOneWidget);
      expect(find.byKey(const ValueKey('social-insurance-reconcile-result')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('social-insurance-config-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('social-form-base')), '20000');
      await tester.tap(find.byKey(const ValueKey('social-form-save')));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kSocialInsuranceCfgPrefsKey), contains('20000'));
      expect(find.textContaining('缴费基数 ¥20000'), findsOneWidget);
    });

    testWidgets('校园卡包：低余额提醒与余额快捷调整', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('campus-cards'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'c1',
            'name': '一食堂饭卡',
            'card_type': 'meal',
            'balance': 18,
            'warn_threshold': 20,
          },
        ]),
      });
      final s = _FakeState();
      addTearDown(s.dispose);
      LifePlannerService.debugUpsert = (path, row) async => <String, dynamic>{'row': row};
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: CampusCardsPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('campus-cards-page')), findsOneWidget);
      expect(find.textContaining('余额 ¥18.00 已低于预警 ¥20.00'), findsOneWidget);
      expect(find.text('¥18'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('campus-card-plus-c1')));
      await tester.pumpAndSettle();
      expect(find.text('¥28'), findsOneWidget);
    });

    testWidgets('租房合同：到期提醒与押金状态机', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('rental-contracts'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'r1',
            'title': '一号公寓',
            'end_date': _ymd(DateTime.now().add(const Duration(days: 15))),
            'rent_amount': 2500,
            'deposit_amount': 3000,
            'deposit_status': 'paid',
          },
        ]),
      });
      final s = _FakeState();
      addTearDown(s.dispose);
      LifePlannerService.debugUpsert = (path, row) async => <String, dynamic>{'row': row};
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: RentalContractsPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('rental-contracts-page')), findsOneWidget);
      expect(find.textContaining('15 天后到期'), findsOneWidget);
      expect(find.text('押金 已付'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('rental-deposit-next-r1')));
      await tester.pumpAndSettle();
      expect(find.text('押金 待退'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('rental-deposit-next-r1')));
      await tester.pumpAndSettle();
      expect(find.text('押金 已退'), findsOneWidget);
    });

    testWidgets('贷款与家庭大额：计算器结果与保存为我的贷款', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      final List<Map<String, dynamic>> saved = <Map<String, dynamic>>[];
      LifePlannerService.debugUpsert = (path, row) async {
        if (path == 'loans') saved.add(Map<String, dynamic>.from(row));
        return <String, dynamic>{'row': row};
      };
      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: LoansPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('loans-page')), findsOneWidget);
      expect(find.text('贷款计算器'), findsOneWidget);
      expect(find.text('月供 ¥4890.17'), findsOneWidget);
      expect(find.text('前 12 期还款计划'), findsOneWidget);
      expect(find.byKey(const ValueKey('loan-calc-result')), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('loan-calc-name')), '我的房贷');
      await tester.tap(find.byKey(const ValueKey('loan-calc-save')));
      await tester.pumpAndSettle();
      expect(saved, hasLength(1));
      expect(saved.single['name'], '我的房贷');
      expect(saved.single['principal'], 1000000);
      expect(saved.single['loan_type'], 'mortgage');
      expect(saved.single['remaining_principal'], 1000000);
      expect((saved.single['monthly_payment'] as num).toDouble(), closeTo(4890.17, 0.5));
    });

    testWidgets('车辆/保单/人情：提醒与汇总渲染', (tester) async {
      _tallViewport(tester);
      SharedPreferences.setMockInitialValues(<String, Object>{
        LifePlannerService.cacheKeyFor('vehicles'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'v1',
            'name': '小汽车',
            'plate_no': '川A12345',
            'insurance_expiry': _ymd(DateTime.now().add(const Duration(days: 10))),
            'maintenance_next_km': 20000,
            'current_km': 19300,
          },
        ]),
        LifePlannerService.cacheKeyFor('insurance-policies'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'i1',
            'name': '重疾险',
            'insured_person': '小明',
            'annual_premium': 3200,
            'expiry_date': _ymd(DateTime.now().add(const Duration(days: 20))),
            'renew_remind_days': 30,
          },
          <String, dynamic>{
            'id': 'i2',
            'name': '寿险',
            'annual_premium': 4500,
            'expiry_date': _ymd(DateTime.now().add(const Duration(days: 400))),
            'renew_remind_days': 30,
          },
        ]),
        LifePlannerService.cacheKeyFor('gift-records'): jsonEncode(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'g1',
            'direction': 'out',
            'counterparty': '张三',
            'event_type': '婚礼',
            'amount': 500,
            'occurred_at': _ymd(DateTime.now()),
            'return_status': 'pending',
            'remind_date': _ymd(DateTime.now().add(const Duration(days: 5))),
          },
          <String, dynamic>{
            'id': 'g2',
            'direction': 'in',
            'counterparty': '李四',
            'event_type': '生日',
            'amount': 800,
            'return_status': 'none',
          },
        ]),
      });
      final s = _FakeState();
      addTearDown(s.dispose);
      LifePlannerService.debugUpsert = (path, row) async => <String, dynamic>{'row': row};

      final svc = LifePlannerService(s);
      addTearDown(svc.dispose);
      await tester.pumpWidget(MaterialApp(home: VehiclesPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('vehicles-page')), findsOneWidget);
      expect(find.textContaining('小汽车'), findsWidgets);
      expect(find.textContaining('10 天后到期'), findsOneWidget);
      expect(find.textContaining('距下次保养 700 km'), findsOneWidget);

      await tester.pumpWidget(MaterialApp(home: InsurancePoliciesPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('insurance-policies-page')), findsOneWidget);
      expect(find.text('年度保费合计 ¥7700'), findsOneWidget);
      expect(find.textContaining('重疾险（小明） 20 天后到期'), findsOneWidget);

      await tester.pumpWidget(MaterialApp(home: GiftsPage(state: s, service: svc)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('gifts-page')), findsOneWidget);
      expect(find.textContaining('待还礼 1 笔'), findsOneWidget);
      expect(find.textContaining('张三'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('gift-mark-returned-g1')));
      await tester.pumpAndSettle();
      expect(find.text('已还礼'), findsWidgets);
      expect(find.textContaining('待还礼 0 笔'), findsOneWidget);
    });

    testWidgets('储蓄目标：进度/里程碑、加一笔、52周/12月挑战预设与删除', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      s.goals = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'g1',
          'title': '旅行基金',
          'goal_type': 'finance',
          'target_value': 1000,
          'current_value': 250,
          'unit': '元',
          'status': 'active',
        },
        <String, dynamic>{
          'id': 'g2',
          'title': '其他目标',
          'goal_type': 'milestone',
          'target_value': 1,
        },
      ];
      await tester.pumpWidget(MaterialApp(home: SavingsGoalsPage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('savings-goals-page')), findsOneWidget);
      expect(find.text('旅行基金'), findsOneWidget);
      expect(find.text('其他目标'), findsNothing);
      expect(find.byKey(const ValueKey('savings-goal-progress-g1')), findsOneWidget);
      expect(find.text('25% · ¥250'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('savings-goal-add-amount-g1')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('savings-add-amount-input')), '100');
      await tester.tap(find.byKey(const ValueKey('savings-add-amount-confirm')));
      await tester.pumpAndSettle();
      expect(s.upserts.last.$1, 'goals');
      expect(s.upserts.last.$2['current_value'], 350);
      expect(find.textContaining('已存 ¥350'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('savings-preset-52w')));
      await tester.pumpAndSettle();
      expect(s.upserts.last.$2['title'], '52 周攒钱挑战');
      expect(s.upserts.last.$2['target_value'], 13780);
      expect(find.text('52 周攒钱挑战'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('savings-preset-12m')));
      await tester.pumpAndSettle();
      expect(s.upserts.last.$2['title'], '12 月攒钱挑战');
      expect(s.upserts.last.$2['target_value'], 7800);
    });

    testWidgets('行程导入：粘贴文本解析预览、编辑勾选并导入足迹（补坐标）', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      await tester.pumpWidget(MaterialApp(home: TripImportPage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('trip-import-page')), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('trip-import-input')),
        'G1234 北京南站 上海虹桥站 2026-12-25 08:00',
      );
      await tester.tap(find.byKey(const ValueKey('trip-import-parse')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('trip-candidate-0')), findsOneWidget);
      expect(find.textContaining('北京 → 上海'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('trip-import-confirm')));
      await tester.pumpAndSettle();
      final imported = s.upserts.where((e) => e.$1 == 'trips').toList();
      expect(imported, hasLength(1));
      final row = imported.single.$2;
      expect(row['city_name'], '上海');
      expect(row['province'], isNotNull);
      expect(row['start_date'], '2026-12-25');
      expect(row['transport_mode'], 'train');
      expect(row['visit_type'], 'travel');
      expect(row['lat'], isA<num>());
      expect(row['lng'], isA<num>());
      expect(find.textContaining('已导入 1 条行程'), findsWidgets);
    });

    testWidgets('账单导入向导：解析预览、确认导入、展示结果与支付事件同步', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      s.importResult = <String, dynamic>{
        'imported': 2,
        'skipped': 1,
        'errors': <dynamic>[
          <String, dynamic>{'row': 5, 'message': '金额格式不正确'},
        ],
        'payment_events': <String, dynamic>{'created': 1, 'skipped': 0},
      };
      await tester.pumpWidget(MaterialApp(home: BillImportPage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('bill-import-page')), findsOneWidget);

      const csv = '''微信支付账单明细,,,
交易时间,交易类型,交易对方,商品,收/支,金额(元),交易单号
2026-12-01 12:00:00,商户消费,某餐厅,午餐,支出,¥25.00,4200001
2026-12-02 09:00:00,转账,张三,转账,收入,100.00,4200002
2026-12-03 09:00:00,商户消费,某店,,支出,abc,4200003''';
      await tester.enterText(find.byKey(const ValueKey('bill-import-input')), csv);
      await tester.pumpAndSettle();
      expect(find.text('识别来源：微信支付'), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-import-preview-list')), findsOneWidget);
      expect(find.byKey(const ValueKey('bill-import-errors')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('bill-import-confirm')));
      await tester.pumpAndSettle();
      expect(s.lastCsv, isNotNull);
      expect(s.lastCsv!.startsWith('交易时间,'), isTrue);
      expect(find.text('导入 2 条 · 跳过 1 条'), findsOneWidget);
      expect(find.textContaining('第 5 行：金额格式不正确'), findsWidgets);
      expect(s.syncAllCalls, 1, reason: '含支付事件时应同步一次');
    });

    testWidgets('预算周期：周期切换、设置预算写周期字段、一键采用建议', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      final now = DateTime.now();
      DateTime prevMonth(int minus, int day) => DateTime(now.year, now.month - minus, day);
      String iso(DateTime d) => d.toUtc().toIso8601String();
      s.transactions = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 't1',
          'type': 'expense',
          'amount': 300.0,
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': iso(prevMonth(1, 10)),
        },
        <String, dynamic>{
          'id': 't2',
          'type': 'expense',
          'amount': 300.0,
          'category': '餐饮',
          'confirm_status': 'confirmed',
          'occurred_at': iso(prevMonth(2, 10)),
        },
        <String, dynamic>{
          'id': 't3',
          'type': 'expense',
          'amount': 100.0,
          'category': '交通',
          'confirm_status': 'confirmed',
          'occurred_at': iso(prevMonth(1, 12)),
        },
      ];
      await tester.pumpWidget(MaterialApp(home: BudgetPeriodPage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('budget-period-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('budget-period-summary')), findsOneWidget);
      expect(find.byKey(const ValueKey('budget-period-suggestion')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('budget-period-type-week')));
      await tester.pumpAndSettle();
      expect(find.textContaining('周预算'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('budget-period-set')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('budget-form-amount')), '500');
      await tester.tap(find.byKey(const ValueKey('budget-form-save')));
      await tester.pumpAndSettle();
      final budgetRows = s.upserts.where((e) => e.$1 == 'budgets').toList();
      expect(budgetRows, hasLength(1));
      expect(budgetRows.single.$2['category'], '总预算');
      expect(budgetRows.single.$2['amount'], 500);
      expect(budgetRows.single.$2['period_type'], 'week');
      expect(budgetRows.single.$2['period_start'], isNotEmpty);
      expect(budgetRows.single.$2['period_end'], isNotEmpty);

      await tester.tap(find.byKey(const ValueKey('budget-period-adopt-suggestion')));
      await tester.pumpAndSettle();
      final allBudgets = s.upserts.where((e) => e.$1 == 'budgets').toList();
      expect(allBudgets.length, greaterThan(1));
      expect(
        allBudgets.any((e) => e.$2['category'] == '餐饮' && e.$2['period_type'] == 'week'),
        isTrue,
      );
      expect(
        allBudgets.any((e) => e.$2['category'] == '总预算' && e.$2['amount'] == 240),
        isTrue,
      );
    });

    testWidgets('成绩与 GPA 增强：目标进度、目标设置 prefs、粘贴导入汇总', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      s.grades = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'g1', 'course_name': '高数', 'score': 92, 'credit': 4, 'semester': '2026秋'},
        <String, dynamic>{'id': 'g2', 'course_name': '英语', 'score': 80, 'credit': 2, 'semester': '2026秋'},
      ];
      await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(state: s, initialTab: 1)));
      await tester.pumpAndSettle();
      expect(find.text('成绩与 GPA（仅自己）'), findsOneWidget);
      expect(find.byKey(const ValueKey('gpa-goal-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('gpa-goal-progress')), findsOneWidget);
      expect(find.byKey(const ValueKey('gpa-paste-import')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('gpa-paste-import')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('grade-import-input')),
        '物理,75,3,2026秋\n化学,88,2,2026秋\n只有名字',
      );
      await tester.pumpAndSettle();
      expect(find.text('可导入 2 门 · 跳过 1 行'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('grade-import-confirm')));
      await tester.pumpAndSettle();
      expect(s.gradesAdded, hasLength(2));
      expect(s.gradesAdded.first['course_name'], '物理');
      expect(find.textContaining('已导入 2 门课程，跳过 1 行'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('gpa-goal-edit')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('gpa-goal-target')), '3.8');
      await tester.enterText(find.byKey(const ValueKey('gpa-goal-credits')), '120');
      await tester.tap(find.byKey(const ValueKey('gpa-goal-save')));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('gpa_goal_v1'), contains('"target_gpa":3.8'));
      expect(prefs.getString('gpa_goal_v1'), contains('"total_credits":120'));
    });

    testWidgets('考试节点：列表展示节点标签，新增弹窗选择节点类型写入 exam row', (tester) async {
      _tallViewport(tester);
      final s = _FakeState();
      addTearDown(s.dispose);
      s.exams = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'e1',
          'name': '四级报名',
          'exam_date': _ymd(DateTime.now().add(const Duration(days: 5))),
          'node_type': 'registration',
        },
        <String, dynamic>{
          'id': 'e2',
          'name': '高数期末',
          'exam_date': _ymd(DateTime.now().add(const Duration(days: 20))),
        },
      ];
      await tester.pumpWidget(MaterialApp(home: SchedulePage(state: s, initialTab: 1)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('schedule-exam-e1')), findsOneWidget);
      expect(find.byKey(const ValueKey('schedule-exam-node-e1')), findsOneWidget);
      expect(find.text('四级报名'), findsOneWidget);
      expect(find.text('高数期末'), findsOneWidget);
      expect(find.text('报名'), findsWidgets);
      expect(find.text('考试'), findsWidgets);

      await tester.tap(find.text('加考试'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).at(0), '六级缴费');
      await tester.tap(find.byKey(const ValueKey('exam-form-node-type')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('缴费').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();
      final exams = s.upserts.where((e) => e.$1 == 'exams').toList();
      expect(exams, hasLength(1));
      expect(exams.single.$2['name'], '六级缴费');
      expect(exams.single.$2['node_type'], 'payment');
      expect(exams.single.$2['owner_id'], 'me');
      expect(exams.single.$2['id'], isNotEmpty);
    });
  });

  group('入口接线', () {
    test('功能目录/设置搜索覆盖新功能关键词', () {
      for (final label in const <String>[
        '生活规划',
        '订阅续费',
        '五险一金与个税',
        '预算周期',
        '账单导入向导',
        '人情往来',
        '成绩与 GPA',
        '校园卡包',
        '考试节点',
        '租房合同与押金',
        '贷款与家庭大额',
        '车辆全生命周期',
        '保单汇总',
        '储蓄目标',
        '行程导入',
      ]) {
        expect(FeatureCatalog.byLabel(label), isNotNull, reason: '功能目录缺少 $label');
      }
      final s = AppState();
      final entries = buildSettingsSearchEntries(s);
      for (final q in const <String>[
        '订阅',
        '五险一金',
        '个税',
        '校园卡',
        '租房',
        '贷款',
        '保单',
        '人情',
        '预算',
        '账单导入',
        '行程导入',
        'gpa',
        '考试节点',
      ]) {
        expect(entries.where((e) => e.matches(q)), isNotEmpty, reason: '设置搜索未命中 $q');
      }
      s.dispose();
    });

    testWidgets('「全部功能」搜索能命中订阅/五险一金/校园卡/租房/贷款/保单/人情/预算/账单/行程/GPA/考试节点', (tester) async {
      _tallViewport(tester);
      final s = AppState()..sceneMode = 'student';
      addTearDown(s.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: ElevatedButton(
                onPressed: () => showHomeAllFeaturesSheet(
                  ctx,
                  state: s,
                  onQuickExpense: () {},
                  onQuickTodo: () {},
                  onOpenAsk: () {},
                  onPickRegion: () {},
                  onOpenOilDetail: () {},
                  onOpenWeather: () {},
                  onOpenTimeline: () {},
                  onAddMetric: () async {},
                ),
                child: const Text('打开全部功能'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开全部功能'));
      await tester.pumpAndSettle();
      const cases = <String, String>{
        '订阅': '订阅续费',
        '五险一金': '五险一金与个税',
        '个税': '五险一金与个税',
        '校园卡': '校园卡包',
        '租房': '租房合同与押金',
        '贷款': '贷款与家庭大额',
        '保单': '保单汇总',
        '人情': '人情往来',
        '预算': '预算周期',
        '账单导入': '账单导入向导',
        '行程导入': '行程导入',
        'GPA': '成绩与 GPA',
        '考试节点': '考试节点',
      };
      final field = find.byType(TextField).first;
      for (final e in cases.entries) {
        await tester.enterText(field, e.key);
        await tester.pumpAndSettle();
        expect(
          find.text(e.value, skipOffstage: false),
          findsWidgets,
          reason: '搜索「${e.key}」未命中 ${e.value}',
        );
      }
    });
  });
}
