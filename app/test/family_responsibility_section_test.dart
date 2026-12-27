// LifeOS 2.8.x · 家庭「谁在负责」只读投影与组件测试。
//
// 覆盖：
// 1) 纯投影：共享待办按负责人（我 / 成员名 / 未指定）分组，稳定排序，排除
//    私人待办、已完成/已删除记录；交接只保留 offered/accepted，并避免同一来源
//    待办被交接重复计数；
// 2) 不发明负责人：缺失/无法识别的 assignee 归入未指定，不会误算成「等我」；
// 3) 组件：顶部摘要、可展开明细、稳定 ValueKey、只读口径，不显示备注/私人待办；
// 4) 空态、AppState 刷新后的自动更新，以及挂载在家庭协作入口页顶部。
//
// 使用假 AppState（只赋值内存缓存、不发网络请求），不触网、不调用 AI。
// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/family_plan/family_responsibility_section.dart';
import 'package:lifeos_app/features/pickup_cards/pickup_cards_models.dart';
import 'package:lifeos_app/pages/family_plan_hub_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Map<String, dynamic> _me = <String, dynamic>{
  'id': 'me',
  'name': '小安',
  'role': 'member',
};

const List<Map<String, dynamic>> _members = <Map<String, dynamic>>[
  <String, dynamic>{'id': 'me', 'name': '小安'},
  <String, dynamic>{'id': 'm2', 'name': '妈妈'},
  <String, dynamic>{'id': 'm3', 'name': '爸爸'},
];

/// 只注入内存缓存的假 AppState；不触发同步、不访问 SharedPreferences。
class _FakeAppState extends AppState {
  _FakeAppState({
    Map<String, dynamic>? me,
    List<Map<String, dynamic>>? members,
    List<Map<String, dynamic>>? todos,
    List<Map<String, dynamic>>? handoffs,
    List<Map<String, dynamic>>? pickupCards,
  }) {
    currentMember = me ?? Map<String, dynamic>.of(_me);
    familyMembers = members ?? List<Map<String, dynamic>>.of(_members);
    this.todos = todos ?? <Map<String, dynamic>>[];
    taskHandoffs = handoffs ?? <Map<String, dynamic>>[];
    this.pickupCards = pickupCards ?? <Map<String, dynamic>>[];
  }

  /// 模拟一次缓存刷新（例如同步完成或接收实时事件）。
  void replace({
    List<Map<String, dynamic>>? todos,
    List<Map<String, dynamic>>? handoffs,
    List<Map<String, dynamic>>? pickupCards,
  }) {
    if (todos != null) this.todos = todos;
    if (handoffs != null) taskHandoffs = handoffs;
    if (pickupCards != null) this.pickupCards = pickupCards;
    notifyListeners();
  }

  @override
  Future<void> syncAll() async {}

  @override
  Future<String> loadChatDraft() async => '';
}

List<Map<String, dynamic>> _widgetTodos() => <Map<String, dynamic>>[
  <String, dynamic>{
    'id': 't1',
    'owner_id': null,
    'title': '买牛奶',
    'assignee_id': 'me',
    'due_date': '2026-12-27',
    'is_completed': 0,
  },
  <String, dynamic>{
    'id': 't2',
    'owner_id': null,
    'title': '交电费',
    'assignee_id': 'm2',
    'due_date': '2026-12-26',
    'is_completed': 0,
  },
  <String, dynamic>{
    'id': 't3',
    'owner_id': null,
    'title': '整理储物间',
    'is_completed': 0,
  },
  <String, dynamic>{
    'id': 't-private',
    'owner_id': 'me',
    'title': '私人待办-不展示',
    'assignee_id': 'me',
    'is_completed': 0,
  },
  <String, dynamic>{
    'id': 't-done',
    'owner_id': null,
    'title': '已完成的待办-不展示',
    'assignee_id': 'me',
    'is_completed': 1,
  },
  <String, dynamic>{
    'id': 't-deleted',
    'owner_id': null,
    'title': '已删除的待办-不展示',
    'deleted_at': '2026-12-25T00:00:00.000Z',
    'is_completed': 0,
  },
];

List<Map<String, dynamic>> _widgetHandoffs() => <Map<String, dynamic>>[
  <String, dynamic>{
    'id': 'h1',
    'owner_id': 'm2',
    'assignee_id': 'me',
    'title': '接孩子',
    'status': 'offered',
    'due_date': '2026-12-28',
    'note': '交接备注-不展示',
  },
  <String, dynamic>{
    'id': 'h2',
    'owner_id': 'me',
    'assignee_id': 'me',
    'accepted_by': 'me',
    'title': '取快递',
    'status': 'accepted',
    'due_date': '2026-12-29',
    'note': '交接备注-不展示',
  },
  <String, dynamic>{
    'id': 'h3',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'title': '修水龙头',
    'status': 'offered',
    'due_date': '2026-12-30',
  },
  <String, dynamic>{
    'id': 'h4',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'accepted_by': 'm2',
    'title': '预约体检',
    'status': 'accepted',
    'due_date': '2026-12-31',
  },
  <String, dynamic>{
    'id': 'h-done',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'title': '已完成的交接-不展示',
    'status': 'completed',
  },
  <String, dynamic>{
    'id': 'h-declined',
    'owner_id': 'm2',
    'assignee_id': 'me',
    'title': '已拒绝的交接-不展示',
    'status': 'declined',
  },
  <String, dynamic>{
    'id': 'h-withdrawn',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'title': '已撤回的交接-不展示',
    'status': 'withdrawn',
  },
  <String, dynamic>{
    'id': 'h-deleted',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'title': '已删除的交接-不展示',
    'status': 'offered',
    'deleted_at': '2026-12-25T00:00:00.000Z',
  },
];

void _useSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Widget _wrapSection(
  AppState state, {
  void Function(String cardId, PickupCard? initialCard)? onOpenPickupCard,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: FamilyResponsibilitySection(
          state: state,
          onOpenPickupCard: onOpenPickupCard,
        ),
      ),
    ),
  );
}

/// 家庭代取卡（服务端 buildPickupCardView 的字段子集）。
List<Map<String, dynamic>> _widgetPickups() => <Map<String, dynamic>>[
  <String, dynamic>{
    'id': 'pc1',
    'title': '驿站大件包裹',
    'status': 'accepted',
    'owner_id': 'm2',
    'owner_name': '妈妈',
    'assignee_id': 'me',
    'assignee_name': '小安',
    'pickup_by': '2026-12-28T10:00:00.000Z',
    'updated_at': '2026-12-27T02:00:00.000Z',
    'reminders': <Map<String, dynamic>>[],
  },
  <String, dynamic>{
    'id': 'pc4',
    'title': '待我确认的代取包裹',
    'status': 'picked_up',
    'owner_id': 'me',
    'owner_name': '小安',
    'assignee_id': 'm2',
    'assignee_name': '妈妈',
    'pickup_by': '2026-12-27T10:00:00.000Z',
    'updated_at': '2026-12-27T03:00:00.000Z',
  },
  <String, dynamic>{
    'id': 'pc2',
    'title': '已关闭的代取卡-不展示',
    'status': 'closed',
    'owner_id': 'me',
    'assignee_id': 'm2',
  },
  <String, dynamic>{
    'id': 'pc3',
    'title': '已撤回的代取卡-不展示',
    'status': 'withdrawn',
    'owner_id': 'me',
  },
  <String, dynamic>{
    'id': 'pc-other',
    'title': '与我无关的代取卡-不展示',
    'status': 'open',
    'owner_id': 'm3',
    'assignee_id': 'm3',
  },
  <String, dynamic>{
    'id': 'pc-deleted',
    'title': '已删除的代取卡-不展示',
    'status': 'accepted',
    'owner_id': 'me',
    'assignee_id': 'm2',
    'deleted_at': '2026-12-26T00:00:00.000Z',
  },
];

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('projectFamilyResponsibility', () {
    test('共享待办与交接按负责人分组、按截止时间稳定排序并去重', () {
      final projection = projectFamilyResponsibility(
        currentMember: _me,
        members: _members,
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 't1',
            'owner_id': null,
            'title': '买牛奶',
            'assignee_id': 'me',
            'due_date': '2026-12-27',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 't2',
            'owner_id': null,
            'title': '交电费',
            'assignee_id': 'm2',
            'due_date': '2026-12-26',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 't3',
            'owner_id': null,
            'title': '整理储物间',
            'is_completed': false,
          },
          <String, dynamic>{
            'id': 't-linked',
            'owner_id': null,
            'title': '被交接代表的待办-不应单独出现',
            'assignee_id': 'm2',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 't-private',
            'owner_id': 'me',
            'title': '私人待办-不应出现',
            'assignee_id': 'me',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 't-done',
            'owner_id': null,
            'title': '已完成待办-不应出现',
            'assignee_id': 'me',
            'is_completed': 1,
          },
          <String, dynamic>{
            'id': 't-done-string',
            'owner_id': null,
            'title': '字符串已完成待办-不应出现',
            'is_completed': 'true',
          },
          <String, dynamic>{
            'id': 't-deleted',
            'owner_id': null,
            'title': '已删除待办-不应出现',
            'deleted_at': '2026-12-25T00:00:00.000Z',
            'is_completed': 0,
          },
          // 同一 id 重复下发，只应出现一次。
          <String, dynamic>{
            'id': 't1',
            'owner_id': null,
            'title': '买牛奶（重复行）',
            'assignee_id': 'me',
            'due_date': '2026-12-27',
            'is_completed': 0,
          },
        ],
        handoffs: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h1',
            'owner_id': 'm2',
            'assignee_id': 'me',
            'title': '接孩子',
            'status': 'offered',
            'due_date': '2026-12-28',
          },
          <String, dynamic>{
            'id': 'h2',
            'owner_id': 'me',
            'assignee_id': 'me',
            'accepted_by': 'me',
            'title': '取快递',
            'status': 'accepted',
            'due_date': '2026-12-29',
          },
          <String, dynamic>{
            'id': 'h3',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '修水龙头',
            'status': 'offered',
            'due_date': '2026-12-30',
          },
          <String, dynamic>{
            'id': 'h4',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'accepted_by': 'm2',
            'title': '预约体检',
            'status': 'accepted',
            'due_date': '2026-12-31',
          },
          <String, dynamic>{
            'id': 'h-linked',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '交接：给妈妈的任务',
            'status': 'offered',
            'source_type': 'todo',
            'source_id': 't-linked',
            'due_date': '2027-01-02',
          },
          <String, dynamic>{
            'id': 'h5',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '旧数据已接手',
            'status': 'accepted',
            'due_date': '2027-01-03',
          },
          <String, dynamic>{
            'id': 'h-done',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '已完成交接-不应出现',
            'status': 'completed',
          },
          <String, dynamic>{
            'id': 'h-declined',
            'owner_id': 'm2',
            'assignee_id': 'me',
            'title': '已拒绝交接-不应出现',
            'status': 'declined',
          },
          <String, dynamic>{
            'id': 'h-withdrawn',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '已撤回交接-不应出现',
            'status': 'withdrawn',
          },
          <String, dynamic>{
            'id': 'h-deleted',
            'owner_id': 'me',
            'assignee_id': 'm2',
            'title': '已删除交接-不应出现',
            'status': 'offered',
            'deleted_at': '2026-12-25T00:00:00.000Z',
          },
          // 同一 id 重复下发，只应出现一次。
          <String, dynamic>{
            'id': 'h1',
            'owner_id': 'm2',
            'assignee_id': 'me',
            'title': '接孩子（重复行）',
            'status': 'offered',
            'due_date': '2026-12-28',
          },
        ],
      );

      expect(projection.total, 9);
      expect(projection.taskCount, 3);
      expect(projection.handoffCount, 6);
      expect(projection.assignedCount, 8);
      expect(projection.unassignedCount, 1);
      expect(projection.waitingForMeCount, 1);
      expect(projection.acceptedByMeCount, 1);
      expect(projection.waitingOthersCount, 4);
      expect(projection.summaryText, '9 项待跟进：8 项有人负责，1 项未指定负责人');

      expect(projection.groups.map((g) => g.key).toList(), <String>[
        'me',
        'member:m2',
        'unassigned',
      ]);
      expect(projection.groups.map((g) => g.label).toList(), <String>[
        '我',
        '妈妈',
        '未指定',
      ]);

      // 组内按截止时间：我（12-27、12-28、12-29）；
      // 妈妈（12-26、12-30、12-31、2027-01-02、2027-01-03）。
      expect(projection.groups[0].items.map((i) => i.id).toList(), <String>[
        'task:t1',
        'handoff:h1',
        'handoff:h2',
      ]);
      expect(projection.groups[1].items.map((i) => i.id).toList(), <String>[
        'task:t2',
        'handoff:h3',
        'handoff:h4',
        'handoff:h-linked',
        'handoff:h5',
      ]);
      expect(projection.groups[2].items.map((i) => i.id).toList(), <String>[
        'task:t3',
      ]);

      final t1 = projection.items.firstWhere((i) => i.id == 'task:t1');
      expect(t1.sourceId, 't1');
      expect(t1.kind, ResponsibilityKind.familyTask);
      expect(t1.kindLabel, '家庭任务');
      expect(t1.title, '买牛奶');
      expect(t1.groupKey, 'me');
      expect(t1.groupLabel, '我');
      expect(t1.nextStep, '由我负责');
      expect(t1.due, '2026-12-27');
      expect(t1.bucket, ResponsibilityBucket.familyTask);

      final h1 = projection.items.firstWhere((i) => i.id == 'handoff:h1');
      expect(h1.kind, ResponsibilityKind.handoff);
      expect(h1.kindLabel, '交接');
      expect(h1.groupLabel, '我');
      expect(h1.nextStep, '等我接手');
      expect(h1.bucket, ResponsibilityBucket.waitingForMe);

      final h2 = projection.items.firstWhere((i) => i.id == 'handoff:h2');
      expect(h2.nextStep, '我已接手，待完成');
      expect(h2.bucket, ResponsibilityBucket.acceptedByMe);

      final h3 = projection.items.firstWhere((i) => i.id == 'handoff:h3');
      expect(h3.groupKey, 'member:m2');
      expect(h3.groupLabel, '妈妈');
      expect(h3.nextStep, '等妈妈接手');
      expect(h3.bucket, ResponsibilityBucket.waitingOthers);

      final h4 = projection.items.firstWhere((i) => i.id == 'handoff:h4');
      expect(h4.nextStep, '妈妈已接手，待完成');
      expect(h4.bucket, ResponsibilityBucket.waitingOthers);

      // accepted 但旧数据缺 accepted_by：按 assignee 归到妈妈，且仍是等别人处理。
      final h5 = projection.items.firstWhere((i) => i.id == 'handoff:h5');
      expect(h5.groupLabel, '妈妈');
      expect(h5.nextStep, '妈妈已接手，待完成');
      expect(h5.bucket, ResponsibilityBucket.waitingOthers);

      final t3 = projection.items.firstWhere((i) => i.id == 'task:t3');
      expect(t3.groupKey, 'unassigned');
      expect(t3.groupLabel, '未指定');
      expect(t3.isUnassigned, isTrue);
      expect(t3.nextStep, '待指定负责人');
      expect(t3.due, isNull);

      // 私人 / 已完成 / 已删除 / 被拒 / 重复行都不进入投影。
      for (final item in projection.items) {
        expect(item.title.contains('不应'), isFalse, reason: item.title);
        expect(item.title.contains('重复行'), isFalse, reason: item.title);
        expect(item.title.contains('私人待办'), isFalse, reason: item.title);
      }
      expect(projection.items.where((i) => i.sourceId == 't1').length, 1);
      expect(projection.items.where((i) => i.sourceId == 'h1').length, 1);
      // 来源待办由交接行代表一次，不再作为家庭任务重复出现。
      expect(
        projection.items.where((i) => i.id == 'task:t-linked').isEmpty,
        isTrue,
      );
      expect(
        projection.items.where((i) => i.id == 'handoff:h-linked').length,
        1,
      );
      expect(
        projection.items.any((i) => i.title.contains('交接备注')),
        isFalse,
        reason: '投影不读取 note 字段',
      );
    });

    test('缺失或无法识别的负责人归入未指定，不把待定交接算成等我接手', () {
      final projection = projectFamilyResponsibility(
        currentMember: <String, dynamic>{'id': 'u1', 'name': '我'},
        members: const <Map<String, dynamic>>[
          <String, dynamic>{'id': 'm2', 'name': '妈妈'},
        ],
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'u1-todo',
            'owner_id': null,
            'title': '我负责的待办',
            'assignee_id': 'u1',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'u2',
            'owner_id': null,
            'title': '负责人不明待办',
            'assignee_id': 'ghost',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'u3',
            'owner_id': null,
            'title': '有名字但不在成员表的待办',
            'assignee_id': 'ghost2',
            'assignee_name': '外婆',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'u4',
            'owner_id': null,
            'title': '没写负责人',
            'is_completed': 0,
          },
        ],
        handoffs: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h1',
            'owner_id': 'm2',
            'assignee_id': '',
            'title': '没写接手人的交接',
            'status': 'offered',
          },
          <String, dynamic>{
            'id': 'h2',
            'owner_id': 'm2',
            'assignee_id': 'u1',
            'title': '等我接手的交接',
            'status': 'offered',
          },
          <String, dynamic>{
            'id': 'h3',
            'owner_id': 'u1',
            'assignee_id': 'm2',
            'title': '旧数据没有 accepted_by',
            'status': 'accepted',
          },
          <String, dynamic>{
            'id': 'h4',
            'owner_id': 'u1',
            'assignee_id': 'm2',
            'accepted_by': 'ghost',
            'title': '别人接手的交接',
            'status': 'accepted',
          },
          <String, dynamic>{
            'id': 'h5',
            'owner_id': 'u1',
            'assignee_id': 'u1',
            'accepted_by': 'm2',
            'title': '我发起、妈妈接手的交接',
            'status': 'accepted',
          },
        ],
      );

      expect(projection.total, 9);
      expect(projection.waitingForMeCount, 1);
      expect(projection.acceptedByMeCount, 0);
      expect(projection.waitingOthersCount, 4);
      expect(projection.taskCount, 4);
      expect(projection.handoffCount, 5);
      expect(projection.assignedCount, 5);
      expect(projection.unassignedCount, 4);
      expect(projection.summaryText, '9 项待跟进：5 项有人负责，4 项未指定负责人');

      // 我 → 其他成员（按姓名排序：外婆、妈妈）→ 未指定。
      expect(projection.groups.map((g) => g.key).toList(), <String>[
        'me',
        'member:ghost2',
        'member:m2',
        'unassigned',
      ]);
      expect(projection.groups.map((g) => g.label).toList(), <String>[
        '我',
        '外婆',
        '妈妈',
        '未指定',
      ]);

      final mine = projection.items.firstWhere((i) => i.id == 'task:u1-todo');
      expect(mine.groupLabel, '我');
      expect(mine.nextStep, '由我负责');

      // 有真实名字（行内 assignee_name）时才用名字，否则一律未指定，不展示 id。
      final named = projection.items.firstWhere((i) => i.id == 'task:u3');
      expect(named.groupKey, 'member:ghost2');
      expect(named.groupLabel, '外婆');
      expect(named.nextStep, '由外婆负责');

      final unknown = projection.items.firstWhere((i) => i.id == 'task:u2');
      expect(unknown.groupKey, 'unassigned');
      expect(unknown.groupLabel, '未指定');
      expect(unknown.nextStep, '待指定负责人');

      final missing = projection.items.firstWhere((i) => i.id == 'task:u4');
      expect(missing.groupKey, 'unassigned');
      expect(missing.nextStep, '待指定负责人');

      final h1 = projection.items.firstWhere((i) => i.id == 'handoff:h1');
      expect(h1.groupKey, 'unassigned');
      expect(h1.bucket, ResponsibilityBucket.waitingOthers);
      expect(h1.nextStep, '待指定接手人');

      final h2 = projection.items.firstWhere((i) => i.id == 'handoff:h2');
      expect(h2.groupKey, 'me');
      expect(h2.bucket, ResponsibilityBucket.waitingForMe);
      expect(h2.nextStep, '等我接手');

      final h3 = projection.items.firstWhere((i) => i.id == 'handoff:h3');
      expect(h3.groupKey, 'member:m2');
      expect(h3.bucket, ResponsibilityBucket.waitingOthers);
      expect(h3.nextStep, '妈妈已接手，待完成');

      final h4 = projection.items.firstWhere((i) => i.id == 'handoff:h4');
      expect(h4.groupKey, 'unassigned');
      expect(h4.bucket, ResponsibilityBucket.waitingOthers);
      expect(h4.nextStep, '待确认谁在跟进');

      // accepted_by 是妈妈：归妈妈，而不是 assignee_id 指向的我。
      final h5 = projection.items.firstWhere((i) => i.id == 'handoff:h5');
      expect(h5.groupKey, 'member:m2');
      expect(h5.bucket, ResponsibilityBucket.waitingOthers);
      expect(h5.nextStep, '妈妈已接手，待完成');

      // 负责人标签里绝不出现内部 id。
      for (final item in projection.items) {
        expect(item.groupLabel.contains('ghost'), isFalse);
        expect(item.groupLabel.contains('u1'), isFalse);
      }
    });

    test('没有可跟进项（含只有私人/已完成/已删除）时投影为空', () {
      final empty = projectFamilyResponsibility(
        currentMember: _me,
        members: _members,
        todos: const <Map<String, dynamic>>[],
        handoffs: const <Map<String, dynamic>>[],
      );
      expect(empty.isEmpty, isTrue);
      expect(empty.total, 0);
      expect(empty.taskCount, 0);
      expect(empty.handoffCount, 0);
      expect(empty.groups, isEmpty);
      expect(empty.items, isEmpty);
      expect(empty.summaryText, '暂无需要跟进的家庭事项');

      final filtered = projectFamilyResponsibility(
        currentMember: _me,
        members: _members,
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'p1',
            'owner_id': 'me',
            'title': '私人待办',
            'assignee_id': 'me',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'c1',
            'owner_id': null,
            'title': '已完成的共享待办',
            'is_completed': 1,
          },
          <String, dynamic>{
            'id': 'del1',
            'owner_id': null,
            'title': '已删除的共享待办',
            'deleted_at': '2026-12-20T00:00:00.000Z',
          },
        ],
        handoffs: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'hc',
            'assignee_id': 'me',
            'title': '已完成交接',
            'status': 'completed',
          },
          <String, dynamic>{
            'id': 'hd',
            'assignee_id': 'me',
            'title': '已拒绝交接',
            'status': 'declined',
          },
          <String, dynamic>{
            'id': 'hw',
            'assignee_id': 'me',
            'title': '已撤回交接',
            'status': 'withdrawn',
          },
          <String, dynamic>{
            'id': 'hx',
            'assignee_id': 'me',
            'title': '已删除交接',
            'status': 'offered',
            'deleted_at': '2026-12-20T00:00:00.000Z',
          },
        ],
      );
      expect(filtered.isEmpty, isTrue);
      expect(filtered.total, 0);
    });
  });

  group('FamilyResponsibilitySection', () {
    testWidgets('顶部摘要、稳定 ValueKey 与可展开的负责人明细', (tester) async {
      _useSurface(tester, const Size(400, 1500));
      final state = _FakeAppState(
        todos: _widgetTodos(),
        handoffs: _widgetHandoffs(),
      );
      await tester.pumpWidget(_wrapSection(state));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('responsibility_section')),
        findsOneWidget,
      );
      expect(find.text('谁在负责'), findsOneWidget);
      expect(find.text('只读'), findsOneWidget);

      // 顶部摘要：总数 / 有人负责 / 未指定 + 每个负责人一组的计数。
      expect(find.text('7 项待跟进：6 项有人负责，1 项未指定负责人'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_summary')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('responsibility_count_me')),
        findsOneWidget,
      );
      expect(find.text('我 3'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_count_member:m2')),
        findsOneWidget,
      );
      expect(find.text('妈妈 3'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_count_unassigned')),
        findsOneWidget,
      );
      expect(find.text('未指定 1'), findsOneWidget);
      expect(find.text('交接：等我接手 1 · 我已接手 1 · 等别人处理 2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_handoff_buckets')),
        findsOneWidget,
      );

      // 折叠时不渲染明细。
      expect(
        find.byKey(const ValueKey('responsibility_details')),
        findsOneWidget,
      );
      expect(find.text('买牛奶'), findsNothing);
      expect(
        find.byKey(const ValueKey('responsibility_item_task:t1')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey('responsibility_details')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 稳定 key：分组与条目（task / handoff 前缀 + 源记录 id）。
      for (final key in const <String>[
        'responsibility_group_me',
        'responsibility_group_member:m2',
        'responsibility_group_unassigned',
        'responsibility_item_task:t1',
        'responsibility_item_handoff:h1',
        'responsibility_item_handoff:h2',
        'responsibility_item_task:t2',
        'responsibility_item_task:t3',
        'responsibility_item_handoff:h3',
        'responsibility_item_handoff:h4',
      ]) {
        expect(
          find.byKey(ValueKey(key)),
          findsOneWidget,
          reason: '缺少稳定 key：$key',
        );
      }
      expect(
        find.byKey(const ValueKey('responsibility_item_task:t-private')),
        findsNothing,
      );

      // 每条的标题、下一步与截止日期。
      expect(find.text('买牛奶'), findsOneWidget);
      expect(find.text('由我负责'), findsOneWidget);
      expect(find.text('截止 2026-12-27'), findsOneWidget);

      expect(find.text('接孩子'), findsOneWidget);
      expect(find.text('等我接手'), findsOneWidget);
      expect(find.text('截止 2026-12-28'), findsOneWidget);

      expect(find.text('取快递'), findsOneWidget);
      expect(find.text('我已接手，待完成'), findsOneWidget);
      expect(find.text('截止 2026-12-29'), findsOneWidget);

      expect(find.text('交电费'), findsOneWidget);
      expect(find.text('由妈妈负责'), findsOneWidget);
      expect(find.text('截止 2026-12-26'), findsOneWidget);

      expect(find.text('修水龙头'), findsOneWidget);
      expect(find.text('等妈妈接手'), findsOneWidget);

      expect(find.text('预约体检'), findsOneWidget);
      expect(find.text('妈妈已接手，待完成'), findsOneWidget);

      expect(find.text('整理储物间'), findsOneWidget);
      expect(find.text('待指定负责人'), findsOneWidget);

      // 组顺序：我 → 妈妈 → 未指定。
      final yMe = tester
          .getTopLeft(find.byKey(const ValueKey('responsibility_group_me')))
          .dy;
      final yMom = tester
          .getTopLeft(
            find.byKey(const ValueKey('responsibility_group_member:m2')),
          )
          .dy;
      final yUnassigned = tester
          .getTopLeft(
            find.byKey(const ValueKey('responsibility_group_unassigned')),
          )
          .dy;
      expect(yMe, lessThan(yMom));
      expect(yMom, lessThan(yUnassigned));

      // 组内按截止时间：t1（12-27）→ h1（12-28）→ h2（12-29）。
      final yT1 = tester
          .getTopLeft(find.byKey(const ValueKey('responsibility_item_task:t1')))
          .dy;
      final yH1 = tester
          .getTopLeft(
            find.byKey(const ValueKey('responsibility_item_handoff:h1')),
          )
          .dy;
      final yH2 = tester
          .getTopLeft(
            find.byKey(const ValueKey('responsibility_item_handoff:h2')),
          )
          .dy;
      expect(yT1, lessThan(yH1));
      expect(yH1, lessThan(yH2));

      // 类型标签、只读口径；不显示交接备注、私人待办与已结束的交接。
      expect(find.text('家庭任务'), findsNWidgets(3));
      expect(find.text('交接'), findsNWidgets(4));
      expect(find.textContaining('统计本机已同步的共享待办、交接与家庭代取卡'), findsOneWidget);
      expect(find.textContaining('未指定 = 原记录没有可识别的负责人'), findsOneWidget);
      for (final hidden in const <String>[
        '私人待办-不展示',
        '交接备注-不展示',
        '已完成的待办-不展示',
        '已删除的待办-不展示',
        '已完成的交接-不展示',
        '已拒绝的交接-不展示',
        '已撤回的交接-不展示',
        '已删除的交接-不展示',
      ]) {
        expect(find.text(hidden), findsNothing, reason: '不应展示：$hidden');
      }
      expect(find.textContaining('交接备注-不展示'), findsNothing);
    });

    testWidgets('没有可跟进项时显示空态，不出现展开明细', (tester) async {
      _useSurface(tester, const Size(400, 900));
      final state = _FakeAppState(
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'p1',
            'owner_id': 'me',
            'title': '私人待办-不展示',
            'assignee_id': 'me',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'c1',
            'owner_id': null,
            'title': '已完成的共享待办-不展示',
            'is_completed': 1,
          },
        ],
        handoffs: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'hc',
            'assignee_id': 'me',
            'title': '已完成交接-不展示',
            'status': 'completed',
          },
          <String, dynamic>{
            'id': 'hd',
            'assignee_id': 'me',
            'title': '已拒绝交接-不展示',
            'status': 'declined',
          },
          <String, dynamic>{
            'id': 'hx',
            'assignee_id': 'me',
            'title': '已删除交接-不展示',
            'status': 'offered',
            'deleted_at': '2026-12-20T00:00:00.000Z',
          },
        ],
      );
      await tester.pumpWidget(_wrapSection(state));
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('谁在负责'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_summary')),
        findsOneWidget,
      );
      expect(find.text('暂无需要跟进的家庭事项'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_details')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('responsibility_handoff_buckets')),
        findsNothing,
      );
      expect(
        find.textContaining('只读 · 仅统计本机已同步的共享待办、交接与家庭代取卡；不包含私人待办。'),
        findsOneWidget,
      );
      expect(find.text('私人待办-不展示'), findsNothing);
      expect(find.text('已完成的交接-不展示'), findsNothing);
    });

    testWidgets('AppState 缓存刷新后只读投影自动更新，不触网', (tester) async {
      _useSurface(tester, const Size(400, 1000));
      final state = _FakeAppState();
      await tester.pumpWidget(_wrapSection(state));
      await tester.pump();
      expect(find.text('暂无需要跟进的家庭事项'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_details')),
        findsNothing,
      );

      // 模拟同步后有了共享待办；只读区块随 ChangeNotifier 更新。
      state.replace(
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'n1',
            'owner_id': null,
            'title': '新同步的待办',
            'assignee_id': 'me',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'n2',
            'owner_id': null,
            'title': '妈妈负责的待办',
            'assignee_id': 'm2',
            'is_completed': 0,
          },
          <String, dynamic>{
            'id': 'n3',
            'owner_id': null,
            'title': '还没人认领的待办',
            'is_completed': 0,
          },
        ],
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('3 项待跟进：2 项有人负责，1 项未指定负责人'), findsOneWidget);
      expect(find.text('我 1'), findsOneWidget);
      expect(find.text('妈妈 1'), findsOneWidget);
      expect(find.text('未指定 1'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_details')),
        findsOneWidget,
      );
      // 没有交接时不显示交接分桶行。
      expect(
        find.byKey(const ValueKey('responsibility_handoff_buckets')),
        findsNothing,
      );

      // 再次刷新清空（例如记录完成 / 被撤回）→ 回到空态。
      state.replace(
        todos: <Map<String, dynamic>>[],
        handoffs: <Map<String, dynamic>>[],
      );
      await tester.pump();
      expect(find.text('暂无需要跟进的家庭事项'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_details')),
        findsNothing,
      );
    });

    testWidgets('已挂载在 FamilyPlanHubPage 顶部并可展开查看负责人', (tester) async {
      _useSurface(tester, const Size(400, 1800));
      final state = _FakeAppState(
        todos: _widgetTodos(),
        handoffs: _widgetHandoffs(),
      );
      await tester.pumpWidget(
        MaterialApp(home: FamilyPlanHubPage(state: state)),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('responsibility_section')),
        findsOneWidget,
      );
      expect(find.text('谁在负责'), findsOneWidget);
      expect(find.text('7 项待跟进：6 项有人负责，1 项未指定负责人'), findsOneWidget);
      expect(find.text('本次买了什么'), findsOneWidget);

      // 入口说明之后、原有分组之前：区块在「本次买了什么」上方。
      final ySection = tester
          .getTopLeft(find.byKey(const ValueKey('responsibility_section')))
          .dy;
      final yPurchase = tester
          .getTopLeft(find.byKey(const ValueKey('plan_hub_purchase')))
          .dy;
      expect(ySection, lessThan(yPurchase));

      await tester.tap(find.byKey(const ValueKey('responsibility_details')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('responsibility_item_task:t1')),
        findsOneWidget,
      );
      expect(find.text('接孩子'), findsOneWidget);
      expect(find.text('私人待办-不展示'), findsNothing);
    });
  });

  group('家庭责任区 · 已接手的家庭代取卡', () {
    test('投影：按身份归组，终态/删除/与我无关不纳入', () {
      final projection = projectFamilyResponsibility(
        currentMember: _me,
        members: _members,
        todos: <Map<String, dynamic>>[],
        handoffs: <Map<String, dynamic>>[],
        pickupCards: _widgetPickups(),
      );
      expect(projection.pickupCount, 2);
      expect(projection.pickupWaitingForMeCount, 1);
      expect(projection.pickupAcceptedByMeCount, 1);
      expect(projection.pickupWaitingOthersCount, 0);
      expect(projection.items.map((e) => e.id).toSet(), <String>{
        'pickup:pc1',
        'pickup:pc4',
      });

      final accepted = projection.items.firstWhere((e) => e.sourceId == 'pc1');
      expect(accepted.kind, ResponsibilityKind.pickup);
      expect(accepted.groupKey, 'me');
      expect(accepted.bucket, ResponsibilityBucket.acceptedByMe);
      expect(accepted.nextStep, '我已接手，待取件');
      expect(accepted.kindLabel, '家庭代取');

      final pickedUp = projection.items.firstWhere((e) => e.sourceId == 'pc4');
      expect(pickedUp.groupKey, 'me');
      expect(pickedUp.bucket, ResponsibilityBucket.waitingForMe);
      expect(pickedUp.nextStep, '家人已取件，待我确认');

      // 妈妈视角：pc1 是我（妈妈）发起、小安已接手 → 等别人；
      // pc4 是我（妈妈）接手了家人的卡 → 等别人确认，归到发起人分组。
      final momView = projectFamilyResponsibility(
        currentMember: <String, dynamic>{'id': 'm2', 'name': '妈妈'},
        members: _members,
        todos: <Map<String, dynamic>>[],
        handoffs: <Map<String, dynamic>>[],
        pickupCards: _widgetPickups(),
      );
      final momPc1 = momView.items.firstWhere((e) => e.sourceId == 'pc1');
      expect(momPc1.groupKey, 'member:me');
      expect(momPc1.bucket, ResponsibilityBucket.waitingOthers);
      expect(momPc1.nextStep, contains('已接手'));
      final momPc4 = momView.items.firstWhere((e) => e.sourceId == 'pc4');
      expect(momPc4.groupKey, 'member:me');
      expect(momPc4.bucket, ResponsibilityBucket.waitingOthers);
      expect(momPc4.nextStep, '我已取件，待小安确认');

      // 没有身份信息时不猜归属。
      final anonymous = projectFamilyResponsibility(
        currentMember: null,
        members: _members,
        todos: <Map<String, dynamic>>[],
        handoffs: <Map<String, dynamic>>[],
        pickupCards: _widgetPickups(),
      );
      expect(anonymous.pickupCount, 0);
    });

    testWidgets('组件展示代取卡并可一键打开对应卡片（不逐卡请求）', (tester) async {
      _useSurface(tester, const Size(400, 1200));
      final opened = <(String, PickupCard?)>[];
      final state = _FakeAppState(pickupCards: _widgetPickups());
      await tester.pumpWidget(
        _wrapSection(
          state,
          onOpenPickupCard: (cardId, card) => opened.add((cardId, card)),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('2 项待跟进：2 项有人负责'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_pickup_buckets')),
        findsOneWidget,
      );
      expect(find.text('家庭代取：待我处理 1 · 我已接手 1 · 等别人处理 0'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('responsibility_details')));
      await tester.pumpAndSettle();
      expect(find.text('驿站大件包裹'), findsOneWidget);
      expect(find.text('待我确认的代取包裹'), findsOneWidget);
      for (final hidden in const <String>[
        '已关闭的代取卡-不展示',
        '已撤回的代取卡-不展示',
        '与我无关的代取卡-不展示',
        '已删除的代取卡-不展示',
      ]) {
        expect(find.text(hidden), findsNothing, reason: '不应展示：$hidden');
      }

      final tile = find.byKey(const ValueKey('responsibility_item_pickup:pc1'));
      await tester.ensureVisible(tile);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(opened.length, 1);
      expect(opened.single.$1, 'pc1');
      expect(opened.single.$2?.id, 'pc1');
      expect(opened.single.$2?.title, '驿站大件包裹');
    });

    testWidgets('代取卡关闭后刷新即从责任区消失', (tester) async {
      _useSurface(tester, const Size(400, 1200));
      final state = _FakeAppState(pickupCards: _widgetPickups());
      await tester.pumpWidget(_wrapSection(state));
      await tester.pump();
      expect(find.text('2 项待跟进：2 项有人负责'), findsOneWidget);

      state.replace(
        pickupCards: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'pc1',
            'title': '驿站大件包裹',
            'status': 'closed',
            'owner_id': 'm2',
            'assignee_id': 'me',
            'pickup_by': '2026-12-28T10:00:00.000Z',
          },
        ],
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('暂无需要跟进的家庭事项'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('responsibility_pickup_buckets')),
        findsNothing,
      );
    });
  });
}
