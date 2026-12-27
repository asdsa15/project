// LifeOS 2.6.x · C 批「家庭任务与车辆交接」Flutter 侧回归测试。
//
// 不访问网络：用内存 Fake 替换 FamilyTasksApi，只验证页面发出的请求体、
// 角色可见性与隐私边界（冲突只显示重叠时段、车辆只分享显式勾选条目与手写备注）。

import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/family_tasks/family_tasks_api.dart';
import 'package:lifeos_app/features/family_tasks/family_tasks_models.dart';
import 'package:lifeos_app/features/family_tasks/family_tasks_page.dart';
import 'package:lifeos_app/services/app_state.dart';
// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

/// 记录页面实际发出的调用，并返回可控的内存数据；不做任何网络请求。
class _FakeFamilyTasksApi extends FamilyTasksApi {
  _FakeFamilyTasksApi(super.state);

  final List<String> actions = [];
  final List<String> targets = [];
  final List<Map<String, dynamic>> bodies = [];

  List<FtOccurrence> occurrences = [];
  List<FtSwap> swaps = [];
  List<FtErrand> errands = [];
  List<FtVehicle> vehicles = [];
  List<FtErrandItem> items = [];

  void _record(String action, Map<String, dynamic> body, [String target = '']) {
    actions.add(action);
    targets.add(target);
    bodies.add(Map<String, dynamic>.from(body));
  }

  @override
  Future<List<FtOccurrence>> fetchChores({required String from, required String to}) async => occurrences;

  @override
  Future<List<FtSwap>> fetchSwaps() async => swaps;

  @override
  Future<Map<String, dynamic>> proposeSwap({required String choreId, required Map<String, dynamic> body}) async {
    _record('proposeSwap', body, choreId);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> respondSwap({
    required String swapId,
    required String action,
    required int expectedVersion,
  }) async {
    _record('respondSwap:$action', <String, dynamic>{'expected_version': expectedVersion}, swapId);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<List<FtErrand>> fetchErrands({String? status}) async {
    if (status == null) return List<FtErrand>.of(errands);
    return errands.where((e) => e.status == status).toList();
  }

  @override
  Future<List<FtVehicle>> fetchOwnedVehicles() async => vehicles;

  @override
  Future<List<FtErrandItem>> fetchErrandItems(String vehicleId) async => items;

  @override
  Future<Map<String, dynamic>> createErrand(Map<String, dynamic> body) async {
    _record('createErrand', body);
    return <String, dynamic>{
      'ok': true,
      'errand': _errandJson(
        id: 'e_new',
        title: '更换机油',
        status: 'open',
        ownerId: 'u_me',
        version: 1,
        due: '2027-01-05',
      ),
    };
  }

  @override
  Future<Map<String, dynamic>> acceptErrand(String id, int expectedVersion) async {
    _record('acceptErrand', <String, dynamic>{'expected_version': expectedVersion}, id);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> completeErrand(String id, Map<String, dynamic> body) async {
    _record('completeErrand', body, id);
    return <String, dynamic>{'ok': true, 'source_updated': true};
  }

  @override
  Future<Map<String, dynamic>> cancelErrand(String id, int expectedVersion) async {
    _record('cancelErrand', <String, dynamic>{'expected_version': expectedVersion}, id);
    return <String, dynamic>{'ok': true};
  }
}

// ---------------------------------------------------------------------------
// 夹具
// ---------------------------------------------------------------------------

String _monday() => ymd(mondayOf(DateTime.now()));

Future<void> _useTallPhone(WidgetTester tester) async {
  // 逻辑尺寸 390 x 2000：足够宽以覆盖真实手机上的行布局，同时让整页卡片无需滚动即可断言。
  tester.view.physicalSize = const Size(1170, 6000);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
}

AppState _makeState() {
  final state = AppState();
  state.currentMember = <String, dynamic>{'id': 'u_me', 'name': '小满', 'role': 'member'};
  state.familyMembers = <Map<String, dynamic>>[
    <String, dynamic>{'id': 'u_me', 'name': '小满', 'role': 'member'},
    <String, dynamic>{'id': 'u_other', 'name': '阿远', 'role': 'member'},
    <String, dynamic>{'id': 'u_third', 'name': '团团', 'role': 'member'},
  ];
  state.transactions = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 't1',
      'owner_id': 'u_me',
      'type': 'expense',
      'amount': 320.5,
      'category': '交通',
      'note': '换机油',
      'occurred_at': '2026-12-20T09:00:00Z',
    },
    <String, dynamic>{
      'id': 't2',
      'owner_id': 'u_me',
      'type': 'income',
      'amount': 100,
      'category': '工资',
      'occurred_at': '2026-12-01T09:00:00Z',
    },
    <String, dynamic>{
      'id': 't3',
      'owner_id': 'u_other',
      'type': 'expense',
      'amount': 88,
      'category': '餐饮',
      'occurred_at': '2026-12-02T09:00:00Z',
    },
    <String, dynamic>{
      'id': 't4',
      'owner_id': 'u_me',
      'type': 'expense',
      'amount': 50,
      'category': '停车',
      'deleted_at': '2026-12-03T09:00:00Z',
      'occurred_at': '2026-12-02T09:00:00Z',
    },
  ];
  return state;
}

Map<String, dynamic> _occJson({
  required String choreId,
  required String title,
  String? date,
  required String assigneeId,
  String assigneeName = '',
  int version = 1,
  bool swapped = false,
  Map<String, dynamic>? conflict,
  Map<String, dynamic>? pendingSwap,
}) {
  return <String, dynamic>{
    'chore_id': choreId,
    'title': title,
    'date': date ?? _monday(),
    'week_start': _monday(),
    'assignee_id': assigneeId,
    'assignee_name': assigneeName,
    'assignee_ref': null,
    'source': swapped ? 'swap' : 'rotation',
    'version': version,
    'swapped': swapped,
    'conflict': conflict,
    'pending_swap': pendingSwap,
  };
}

Map<String, dynamic> _swapJson({
  required String id,
  required String choreId,
  required String choreTitle,
  required String occurrenceDate,
  required String fromAssigneeId,
  required String fromAssigneeName,
  required String targetId,
  required String targetName,
  required String status,
  required int version,
  int occurrenceVersion = 1,
}) {
  final proposed = status == swapStatusProposed;
  return <String, dynamic>{
    'id': id,
    'chore_id': choreId,
    'chore_title': choreTitle,
    'occurrence_date': occurrenceDate,
    'week_start': _monday(),
    'proposer_id': fromAssigneeId,
    'proposer_name': fromAssigneeName,
    'from_assignee_id': fromAssigneeId,
    'from_assignee_name': fromAssigneeName,
    'target_id': targetId,
    'target_name': targetName,
    'status': status,
    'version': version,
    'occurrence_version': occurrenceVersion,
    'expires_at': proposed ? '2026-12-28T10:00:00Z' : null,
    'responded_at': proposed ? null : '2026-12-26T10:00:00Z',
    'created_at': '2026-12-26T09:00:00Z',
    'updated_at': '2026-12-26T09:00:00Z',
  };
}

Map<String, dynamic> _errandJson({
  required String id,
  required String title,
  required String status,
  required String ownerId,
  String? assigneeId,
  int version = 1,
  String due = '2027-01-05',
  String? originalDue,
  String? note,
  String? nextDue,
  bool hasLinkedExpense = false,
  String? linkedTransactionId,
  String? completedBy,
}) {
  final acceptedOrDone = status == errandStatusAccepted || status == errandStatusCompleted;
  return <String, dynamic>{
    'id': id,
    'title': title,
    'due_date': due,
    'original_due_date': originalDue ?? due,
    'note': note,
    'owner_id': ownerId,
    'assignee_id': assigneeId,
    'is_open_pool': status == errandStatusOpen && assigneeId == null,
    'status': status,
    'version': version,
    'next_due_date': nextDue,
    'has_linked_expense': hasLinkedExpense,
    'linked_transaction_id': linkedTransactionId,
    'accepted_at': acceptedOrDone ? '2026-12-22T03:00:00Z' : null,
    'completed_by': completedBy,
    'completed_at': status == errandStatusCompleted ? '2026-12-23T03:00:00Z' : null,
    'cancelled_by': status == errandStatusCancelled ? ownerId : null,
    'cancelled_at': status == errandStatusCancelled ? '2026-12-24T03:00:00Z' : null,
    'created_at': '2026-12-20T02:00:00Z',
    'updated_at': '2026-12-21T02:00:00Z',
  };
}

Future<void> _openVehicleTab(WidgetTester tester, AppState state, _FakeFamilyTasksApi api) async {
  await _useTallPhone(tester);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(useMaterial3: true),
    home: FamilyTasksPage(state: state, api: api),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.text('车辆交接'));
  await tester.pumpAndSettle();
}

// ---------------------------------------------------------------------------
// 纯模型 / 请求体测试
// ---------------------------------------------------------------------------

void main() {
  group('family tasks models', () {
    test('create errand body carries only the chosen source and the explicit shared note', () {
      const item = FtErrandItem(
        sourceType: 'maintenance_plan',
        sourceRef: 'plan_1',
        name: '更换机油',
        dueDate: '2027-01-05',
        lastDoneAt: null,
      );
      final body = buildCreateErrandBody(vehicleId: 'v1', item: item, sharedNote: '  周六上午我来换机油  ');
      expect(body, <String, dynamic>{
        'vehicle_id': 'v1',
        'source_type': 'maintenance_plan',
        'source_ref': 'plan_1',
        'shared_note': '周六上午我来换机油',
      });
      // 没有批量上传、来源备注、车牌或任务名的出口。
      for (final forbidden in ['note', 'share_source_note', 'plate', 'name', 'due_date', 'assignee_id', 'original_due_date']) {
        expect(body.containsKey(forbidden), isFalse, reason: 'body 不应出现 $forbidden');
      }

      final assigned = buildCreateErrandBody(vehicleId: 'v1', item: item, sharedNote: '   ', assigneeId: 'u_other');
      expect(assigned, <String, dynamic>{
        'vehicle_id': 'v1',
        'source_type': 'maintenance_plan',
        'source_ref': 'plan_1',
        'assignee_id': 'u_other',
      });
    });

    test('source item model never parses a private note', () {
      final item = FtErrandItem.fromJson(<String, dynamic>{
        'source_type': 'vehicle_field',
        'source_ref': 'insurance_due_date',
        'name': '保险到期',
        'due_date': '2027-03-01',
        'note': '私人备注：保单号 12345',
      });
      expect(item.name, '保险到期');
      expect(item.lastDoneAt, isNull);
      // 若未来误加了 note 字段，下面的 json 序列化断言会失败提醒。
      expect(item.toString().contains('保单号'), isFalse);
    });

    test('propose body omits default TTL and sends explicit expiry in UTC', () {
      final base = buildProposeSwapBody(date: '2026-12-28', targetId: 'u_other', expectedVersion: 5);
      expect(base, <String, dynamic>{
        'date': '2026-12-28',
        'target_id': 'u_other',
        'expected_version': 5,
      });
      expect(base.containsKey('expires_at'), isFalse);

      final expiring = buildProposeSwapBody(
        date: '2026-12-28',
        targetId: 'u_other',
        expectedVersion: 5,
        expiresAt: DateTime.utc(2026, 12, 29, 10),
      );
      expect(expiring['expires_at'], '2026-12-29T10:00:00.000Z');
    });

    test('expense picker keeps only own non-deleted expenses', () {
      final rows = _makeState().transactions;
      final list = FtExpense.listFromTransactions(rows, 'u_me');
      expect(list.map((e) => e.id).toList(), <String>['t1']);
      expect(list.single.displayTitle, '交通 · 换机油');
      expect(list.single.dateShort, '2026-12-20');
      expect(list.single.amount, 320.5);
    });

    test('conflict payload is optional and masks shifts to time ranges only', () {
      final other = FtOccurrence.fromJson(_occJson(choreId: 'c1', title: '洗碗', assigneeId: 'u_other'));
      expect(other.conflict, isNull);
      expect(other.hasConflict, isFalse);

      final mine = FtOccurrence.fromJson(_occJson(
        choreId: 'c1',
        title: '洗碗',
        assigneeId: 'u_me',
        conflict: <String, dynamic>{
          'conflict': true,
          'shifts': <Map<String, dynamic>>[
            <String, dynamic>{'start': '20:00', 'end': '06:00'},
          ],
        },
      ));
      expect(mine.hasConflict, isTrue);
      expect(mine.conflict!.maskedTimes, '20:00–次日06:00');
      expect(maskShiftRange('09:00', '17:00'), '09:00–17:00');
      expect(maskShiftRange('20:00', '06:00'), '20:00–次日06:00');
    });

    test('complete body only adds explicitly chosen expense and next due date', () {
      expect(buildCompleteErrandBody(expectedVersion: 4), <String, dynamic>{'expected_version': 4});
      expect(
        buildCompleteErrandBody(expectedVersion: 6, transactionId: 't1', nextDueDate: '2027-02-01'),
        <String, dynamic>{'expected_version': 6, 'transaction_id': 't1', 'next_due_date': '2027-02-01'},
      );
    });
  });

  // -------------------------------------------------------------------------
  // 家务轮值页
  // -------------------------------------------------------------------------
  testWidgets('chores tab: conflict banner is self-only and swaps send expected_version', (WidgetTester tester) async {
    await _useTallPhone(tester);
    final state = _makeState();
    final monday = _monday();
    final incoming = _swapJson(
      id: 'swap_in',
      choreId: 'c2',
      choreTitle: '洗碗',
      occurrenceDate: monday,
      fromAssigneeId: 'u_other',
      fromAssigneeName: '阿远',
      targetId: 'u_me',
      targetName: '小满',
      status: swapStatusProposed,
      version: 7,
      occurrenceVersion: 2,
    );
    final accepted = _swapJson(
      id: 'swap_done',
      choreId: 'c4',
      choreTitle: '擦窗',
      occurrenceDate: monday,
      fromAssigneeId: 'u_other',
      fromAssigneeName: '阿远',
      targetId: 'u_third',
      targetName: '团团',
      status: swapStatusAccepted,
      version: 9,
    );
    final api = _FakeFamilyTasksApi(state)
      ..occurrences = <FtOccurrence>[
        FtOccurrence.fromJson(_occJson(
          choreId: 'c1',
          title: '倒垃圾',
          assigneeId: 'u_me',
          assigneeName: '小满',
          version: 5,
          conflict: <String, dynamic>{
            'conflict': true,
            'shifts': <Map<String, dynamic>>[
              <String, dynamic>{'start': '20:00', 'end': '06:00'},
            ],
            // 即使服务端意外多带了字段，客户端模型与界面也只按起止时间展示。
            'reason': '夜班：仓库盘点，请不要告诉其他家人',
          },
        )),
        FtOccurrence.fromJson(_occJson(
          choreId: 'c2',
          title: '洗碗',
          assigneeId: 'u_other',
          assigneeName: '阿远',
          version: 2,
          pendingSwap: incoming,
        )),
        FtOccurrence.fromJson(_occJson(
          choreId: 'c3',
          title: '浇花',
          assigneeId: 'u_me',
          assigneeName: '小满',
          version: 1,
          conflict: <String, dynamic>{'conflict': false, 'shifts': <Map<String, dynamic>>[]},
        )),
        FtOccurrence.fromJson(_occJson(
          choreId: 'c4',
          title: '擦窗',
          assigneeId: 'u_third',
          assigneeName: '团团',
          version: 3,
          swapped: true,
        )),
      ]
      ..swaps = <FtSwap>[FtSwap.fromJson(incoming), FtSwap.fromJson(accepted)];

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: FamilyTasksPage(state: state, api: api),
    ));
    await tester.pumpAndSettle();

    // 四张轮值卡都在：冲突提示只有本人轮值且确有冲突的那一张。
    expect(find.text('倒垃圾'), findsOneWidget);
    expect(find.text('洗碗'), findsWidgets);
    expect(find.text('浇花'), findsOneWidget);
    expect(find.text('擦窗'), findsWidgets);
    expect(find.text('本轮轮值：阿远'), findsOneWidget);
    expect(find.text('本轮轮值：小满（我）'), findsNWidgets(2));
    expect(find.text('与你在该时段的排班冲突'), findsOneWidget);
    expect(find.text('重叠时段：20:00–次日06:00'), findsOneWidget);
    expect(find.text('仅你可见，其他家庭成员看不到你的排班信息'), findsOneWidget);
    expect(find.text('该时段与你的排班不冲突'), findsOneWidget);
    // 唯一冲突只属于 c1（无待处理换班），所以「发起换班」只出现在 c1 / c3 这两张本人卡上。
    expect(find.byKey(ValueKey('ft-propose:c1:$monday')), findsOneWidget);
    expect(find.byKey(ValueKey('ft-propose:c3:$monday')), findsOneWidget);
    expect(find.byKey(ValueKey('ft-propose:c2:$monday')), findsNothing);
    expect(find.byKey(ValueKey('ft-propose:c4:$monday')), findsNothing);

    // 家庭侧载荷/界面不出现班次名称或原因。
    expect(find.textContaining('夜班'), findsNothing);
    expect(find.textContaining('仓库盘点'), findsNothing);
    expect(find.textContaining('原因'), findsNothing);

    // 待回应的换班出现在本人卡片上：阿远想请我接手。
    expect(find.text('阿远 想请你接手这一轮轮值'), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-swap-accept:swap_in:occ')), findsOneWidget);

    // 发起一次性换班：未选人不能提交；默认 48 小时不发送 expires_at。
    await tester.tap(find.byKey(ValueKey('ft-propose:c1:$monday')));
    await tester.pumpAndSettle();
    expect(find.text('发起一次性换班'), findsOneWidget);
    FilledButton submitButton() =>
        tester.widget<FilledButton>(find.byKey(const ValueKey('ft-swap-sheet-submit')));
    expect(submitButton().onPressed, isNull);
    expect(find.byKey(const ValueKey('ft-swap-target:u_me')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ft-swap-target:u_third')));
    await tester.pumpAndSettle();
    expect(submitButton().onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('ft-swap-sheet-submit')));
    await tester.pumpAndSettle();

    expect(api.actions, <String>['proposeSwap']);
    expect(api.targets, <String>['c1']);
    expect(api.bodies.single, <String, dynamic>{
      'date': monday,
      'target_id': 'u_third',
      'expected_version': 5,
    });
    expect(find.text('已发起换班请求，等待对方回应'), findsOneWidget);

    // 接受待回应的换班（T13）：先看三栏影响；预览与取消都不发写请求，确认后才携带该请求
    // 当前的 version（7），而不是轮值的 version（2）。
    await tester.tap(find.byKey(const ValueKey('ft-swap-accept:swap_in:occ')));
    await tester.pumpAndSettle();
    expect(find.text('接下这次换班前，先看影响'), findsOneWidget);
    expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsOneWidget);
    expect(find.byKey(const ValueKey('change-impact-section-keep')), findsOneWidget);
    expect(find.byKey(const ValueKey('change-impact-section-manual_check')), findsOneWidget);
    expect(find.textContaining('后续轮值仍按原顺序进行'), findsOneWidget);
    expect(find.textContaining('不改家务的轮值顺序'), findsOneWidget);
    // 只打开预览：还没调用 respondSwap，任何写入都没有发生。
    expect(api.actions.last, 'proposeSwap');
    expect(find.widgetWithText(FilledButton, '确认接下'), findsOneWidget);

    // 先点「先不接」：关闭弹层，仍然是零写入。
    await tester.tap(find.byKey(const ValueKey('change-impact-cancel')));
    await tester.pumpAndSettle();
    expect(find.text('接下这次换班前，先看影响'), findsNothing);
    expect(api.actions.last, 'proposeSwap');

    // 再打开并确认：此时才调用原来的 respondSwap（带预览时的请求 version）。
    await tester.tap(find.byKey(const ValueKey('ft-swap-accept:swap_in:occ')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ft-swap-confirm:swap_in')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'respondSwap:accept');
    expect(api.targets.last, 'swap_in');
    expect(api.bodies.last, <String, dynamic>{'expected_version': 7});
    expect(find.text('已接受换班，本次轮值已更新'), findsOneWidget);

    // 换班列表里的婉拒同样带 expected_version；历史记录只做展示。
    await tester.tap(find.byKey(const ValueKey('ft-swap-decline:swap_in:row')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'respondSwap:decline');
    expect(api.targets.last, 'swap_in');
    expect(api.bodies.last, <String, dynamic>{'expected_version': 7});
    expect(find.text('已婉拒换班，原轮值人保持不变'), findsOneWidget);
  });

  // -------------------------------------------------------------------------
  // 车辆交接页
  // -------------------------------------------------------------------------
  testWidgets('vehicle tab: role-gated actions, owner-only expense link and due-date-safe cancel', (WidgetTester tester) async {
    final state = _makeState();
    final api = _FakeFamilyTasksApi(state)
      ..errands = <FtErrand>[
        FtErrand.fromJson(_errandJson(
          id: 'e1',
          title: '更换机油',
          status: errandStatusOpen,
          ownerId: 'u_other',
          version: 1,
          due: '2027-01-06',
          note: '周六上午顺路去换机油，费用约 300 元',
        )),
        FtErrand.fromJson(_errandJson(
          id: 'e2',
          title: '车辆年检',
          status: errandStatusAccepted,
          ownerId: 'u_other',
          assigneeId: 'u_me',
          version: 4,
          due: '2027-01-10',
        )),
        FtErrand.fromJson(_errandJson(
          id: 'e3',
          title: '轮胎换位',
          status: errandStatusOpen,
          ownerId: 'u_me',
          assigneeId: 'u_third',
          version: 3,
          due: '2027-01-08',
        )),
        FtErrand.fromJson(_errandJson(
          id: 'e4',
          title: '空调滤芯',
          status: errandStatusCompleted,
          ownerId: 'u_me',
          assigneeId: 'u_other',
          completedBy: 'u_me',
          version: 5,
          due: '2026-12-20',
          nextDue: '2027-01-15',
          hasLinkedExpense: true,
          linkedTransactionId: 't1',
        )),
        FtErrand.fromJson(_errandJson(
          id: 'e5',
          title: '补胎',
          status: errandStatusCancelled,
          ownerId: 'u_me',
          version: 6,
          due: '2027-01-12',
          originalDue: '2027-01-12',
        )),
        FtErrand.fromJson(_errandJson(
          id: 'e6',
          title: '保养预约',
          status: errandStatusAccepted,
          ownerId: 'u_me',
          assigneeId: 'u_other',
          version: 6,
          due: '2027-01-20',
        )),
      ];

    await _openVehicleTab(tester, state, api);

    // 家庭侧只看到选中的共享备注；开放池 / 指定 / 接手人 / 完成人按状态区分。
    expect(find.text('更换机油'), findsOneWidget);
    expect(find.text('车主分享的备注'), findsOneWidget);
    expect(find.text('周六上午顺路去换机油，费用约 300 元'), findsOneWidget);
    expect(find.text('开放池 · 家人都可接手'), findsOneWidget);
    expect(find.text('指定给 团团 · 等待接受'), findsOneWidget);
    expect(find.text('接手人：我'), findsOneWidget);
    expect(find.text('完成人：我'), findsOneWidget);
    expect(find.text('已关联支出'), findsOneWidget);
    expect(find.text('下次维护 2027-01-15'), findsOneWidget);
    expect(find.text('已取消 · 原到期日保持不变'), findsOneWidget);
    expect(find.textContaining('到期日 2027-01-12'), findsOneWidget);
    expect(find.text('车主：阿远'), findsNWidgets(2));
    expect(find.text('车主：我'), findsNWidgets(4));
    expect(find.textContaining('车牌与私人保养备注不会同步给家庭成员'), findsOneWidget);

    // 接受任务：开放池里任何成员都能接受。
    expect(find.byKey(const ValueKey('ft-errand-accept:e1')), findsOneWidget);
    // 已指定给别人：其他人看不到「接受」按钮。
    expect(find.byKey(const ValueKey('ft-errand-accept:e3')), findsNothing);
    expect(find.byKey(const ValueKey('ft-errand-complete:e3')), findsNothing);
    // 已完成 / 已取消不再有任何操作。
    for (final id in <String>['e4', 'e5']) {
      expect(find.byKey(ValueKey('ft-errand-accept:$id')), findsNothing);
      expect(find.byKey(ValueKey('ft-errand-complete:$id')), findsNothing);
      expect(find.byKey(ValueKey('ft-errand-cancel:$id')), findsNothing);
    }
    // 非车主不能取消、也不能拿到「完成任务」按钮之前的越权入口：e2 的接手人是我，可完成但不能取消。
    expect(find.byKey(const ValueKey('ft-errand-cancel:e2')), findsNothing);
    expect(find.byKey(const ValueKey('ft-errand-complete:e2')), findsOneWidget);
    // 车主（我）可以取消/完成自己发布的已接手任务，但不能对自己已指定给别人的待接受任务越权「完成」。
    expect(find.byKey(const ValueKey('ft-errand-cancel:e6')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-errand-complete:e6')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-errand-cancel:e3')), findsOneWidget);
    // 自己指定的待接受任务即使指定对象不是自己，也没有接受按钮（e3 已断言）；自己给自己指定时才有，这里无此夹具。

    await tester.tap(find.byKey(const ValueKey('ft-errand-accept:e1')));
    await tester.pumpAndSettle();
    expect(api.actions, <String>['acceptErrand']);
    expect(api.targets, <String>['e1']);
    expect(api.bodies, <Map<String, dynamic>>[
      <String, dynamic>{'expected_version': 1},
    ]);
    expect(find.text('已接受任务，完成后记得回到这里标记完成'), findsOneWidget);

    // 车主取消任务：对话框明确说明原到期日保留、私人记录不动。
    await tester.tap(find.byKey(const ValueKey('ft-errand-cancel:e3')));
    await tester.pumpAndSettle();
    expect(find.text('取消这个车辆任务？'), findsOneWidget);
    expect(find.textContaining('原到期日 2027-01-08 会保留'), findsOneWidget);
    expect(find.textContaining('车辆资料与保养计划中的私人记录不会被删除或改动'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ft-cancel-confirm')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'cancelErrand');
    expect(api.targets.last, 'e3');
    expect(api.bodies.last, <String, dynamic>{'expected_version': 3});
    expect(find.text('已取消任务，原到期日保持不变'), findsOneWidget);

    // 接手人（我）完成任务：非车主看不到支出关联入口，请求体只有 expected_version。
    await tester.tap(find.byKey(const ValueKey('ft-errand-complete:e2')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ft-complete-confirm')), findsOneWidget);
    expect(find.textContaining('只有车主可以把这次维护关联到已有支出'), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-pick-expense')), findsNothing);
    expect(find.byKey(const ValueKey('ft-pick-next-due')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ft-complete-confirm')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'completeErrand');
    expect(api.targets.last, 'e2');
    expect(api.bodies.last, <String, dynamic>{'expected_version': 4});
    expect(find.text('任务已完成'), findsOneWidget);

    // 车主完成任务：可关联本人支出、设置下次维护日期；只列出本人有效支出。
    await tester.tap(find.byKey(const ValueKey('ft-errand-complete:e6')));
    await tester.pumpAndSettle();
    expect(find.text('关联已有支出（可选）'), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-pick-expense')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ft-pick-expense')));
    await tester.pumpAndSettle();
    expect(find.text('选择要关联的支出'), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-expense:none')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-expense:t1')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-expense:t2')), findsNothing); // 收入
    expect(find.byKey(const ValueKey('ft-expense:t3')), findsNothing); // 其他成员的支出
    expect(find.byKey(const ValueKey('ft-expense:t4')), findsNothing); // 已删除
    await tester.tap(find.byKey(const ValueKey('ft-expense:t1')));
    await tester.pumpAndSettle();
    expect(find.text('交通 · 换机油'), findsOneWidget);
    expect(find.textContaining('¥320.50'), findsOneWidget);

    final expectedNext = addDays(DateTime.now(), 30);
    await tester.tap(find.byKey(const ValueKey('ft-pick-next-due')));
    await tester.pumpAndSettle();
    expect(find.text('选择下次维护日期'), findsOneWidget);
    final dayCell = find.descendant(of: find.byType(Dialog), matching: find.text('${expectedNext.day}'));
    expect(dayCell, findsWidgets);
    await tester.tap(dayCell.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('下次维护：${ymd(expectedNext)}'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ft-complete-confirm')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'completeErrand');
    expect(api.targets.last, 'e6');
    expect(api.bodies.last, <String, dynamic>{
      'expected_version': 6,
      'transaction_id': 't1',
      'next_due_date': ymd(expectedNext),
    });
    expect(find.text('任务已完成，已关联所选支出，下一次维护日期已更新'), findsOneWidget);

    // 不点任何选项直接完成时，不携带可选的支出 / 下次日期字段。
    await tester.tap(find.byKey(const ValueKey('ft-errand-complete:e6')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ft-complete-confirm')));
    await tester.pumpAndSettle();
    expect(api.actions.last, 'completeErrand');
    expect(api.bodies.last, <String, dynamic>{'expected_version': 6});
  });

  // -------------------------------------------------------------------------
  // 发起车辆任务
  // -------------------------------------------------------------------------
  testWidgets('create errand shares only the selected item and the explicit note', (WidgetTester tester) async {
    final state = _makeState();
    final api = _FakeFamilyTasksApi(state)
      ..errands = <FtErrand>[]
      ..vehicles = <FtVehicle>[const FtVehicle(id: 'v1', name: '我的白色轿车')]
      ..items = <FtErrandItem>[
        FtErrandItem.fromJson(<String, dynamic>{
          'source_type': 'vehicle_field',
          'source_ref': 'insurance_due_date',
          'name': '保险到期',
          'due_date': '2027-03-01',
          'note': '私人：保单号 12345',
        }),
        FtErrandItem.fromJson(<String, dynamic>{
          'source_type': 'maintenance_plan',
          'source_ref': 'plan_1',
          'name': '更换机油',
          'due_date': '2027-01-05',
          'last_done_at': '2026-07-01',
          'note': '发动机有异响，别告诉家人',
        }),
      ];

    await _openVehicleTab(tester, state, api);
    expect(find.text('还没有车辆交接任务'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ft-create-errand')));
    await tester.pumpAndSettle();

    // 只有一辆车时自动选中并加载条目。
    expect(find.text('发起车辆任务'), findsNWidgets(2)); // 页面按钮 + 面板标题
    expect(find.text('我的白色轿车'), findsOneWidget);
    final planFinder = find.byKey(const ValueKey('ft-errand-item:maintenance_plan::plan_1'));
    final fieldFinder = find.byKey(const ValueKey('ft-errand-item:vehicle_field::insurance_due_date'));
    expect(planFinder, findsOneWidget);
    expect(fieldFinder, findsOneWidget);
    // 来源私有备注不会出现在面板里（模型压根不解析 note）。
    expect(find.textContaining('发动机有异响'), findsNothing);
    expect(find.textContaining('保单号'), findsNothing);

    FilledButton submitButton() =>
        tester.widget<FilledButton>(find.byKey(const ValueKey('ft-errand-sheet-submit')));
    expect(submitButton().onPressed, isNull); // 未勾选条目不能发布

    await tester.tap(planFinder);
    await tester.pumpAndSettle();
    expect(submitButton().onPressed, isNotNull);
    // 只选了一项：条目列表外的保险到期没有选中标记，也不会进入请求。
    expect(find.text('保养计划 · 到期日 2027-01-05'), findsOneWidget);
    expect(find.text('上次 2026-07-01'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('ft-shared-note-field')), '  周六上午我来换机油  ');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ft-errand-sheet-submit')));
    await tester.pumpAndSettle();

    expect(api.actions, <String>['createErrand']);
    expect(api.bodies.single, <String, dynamic>{
      'vehicle_id': 'v1',
      'source_type': 'maintenance_plan',
      'source_ref': 'plan_1',
      'shared_note': '周六上午我来换机油',
    });
    for (final forbidden in ['assignee_id', 'name', 'title', 'due_date', 'original_due_date', 'plate', 'note', 'share_source_note']) {
      expect(api.bodies.single.containsKey(forbidden), isFalse, reason: '发布请求不应包含 $forbidden');
    }
    expect(api.bodies.single.toString().contains('发动机'), isFalse);
    expect(find.text('已发布车辆任务，家人可以查看并接手'), findsOneWidget);

    // 开放池：发布后不上送 assignee_id；指定成员时才上送。
    await tester.tap(find.byKey(const ValueKey('ft-create-errand')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ft-vehicle:v1')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-errand-item:maintenance_plan::plan_1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ft-errand-item:maintenance_plan::plan_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ft-assignee:u_third')));
    await tester.pumpAndSettle();
    expect(find.textContaining('只有 团团 可以接受该任务'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('ft-shared-note-field')), '请团团帮忙预约');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ft-errand-sheet-submit')));
    await tester.pumpAndSettle();
    expect(api.actions, <String>['createErrand', 'createErrand']);
    expect(api.bodies.last, <String, dynamic>{
      'vehicle_id': 'v1',
      'source_type': 'maintenance_plan',
      'source_ref': 'plan_1',
      'shared_note': '请团团帮忙预约',
      'assignee_id': 'u_third',
    });
    expect(api.bodies.last.containsKey('name'), isFalse);
    expect(api.bodies.last.containsKey('due_date'), isFalse);
    expect(api.bodies.last.containsKey('original_due_date'), isFalse);
  });

  // -------------------------------------------------------------------------
  // 空 / 错误态不泄露排班信息
  // -------------------------------------------------------------------------
  testWidgets('empty vehicle pool hides member actions and explains what can be shared', (WidgetTester tester) async {
    final state = _makeState();
    final api = _FakeFamilyTasksApi(state);
    await _openVehicleTab(tester, state, api);
    expect(find.text('还没有车辆交接任务'), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-create-errand')), findsOneWidget);
    expect(find.byKey(const ValueKey('ft-errand-accept:e1')), findsNothing);
    expect(find.textContaining('车牌与私人保养备注不会同步给家庭成员'), findsOneWidget);
  });
}
