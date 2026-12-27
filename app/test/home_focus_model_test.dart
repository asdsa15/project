// ignore_for_file: deprecated_member_use

// 首页「现在做什么」聚焦卡：
// - 纯投影：优先级（等我确认 > 今天/逾期 > 临近截止）、到期升序、稳定 id 决胜、
//   最多两条摘要、无候选项时隐藏；
// - 候选收集：只消费 AppState 的 todos/taskHandoffs，不臆造归属或数量；
// - 卡片：一条主事项 + 最多两条摘要；空投影不渲染；360dp + 2x 字号不溢出。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/widgets/home/home_focus_card.dart';
import 'package:lifeos_app/widgets/home/home_focus_model.dart';

HomeFocusCandidate _candidate(
  String id, {
  String? title,
  DateTime? due,
  bool confirm = false,
  bool waiting = false,
  bool completed = false,
  bool ignored = false,
  HomeFocusSource source = HomeFocusSource.todo,
  String? subtitle,
  String? note,
}) {
  return HomeFocusCandidate(
    id: id,
    title: title ?? '事项 $id',
    source: source,
    dueAt: due,
    requiresMyConfirmation: confirm,
    waitingOnOthers: waiting,
    isCompleted: completed,
    isIgnored: ignored,
    subtitle: subtitle,
    note: note,
  );
}

void main() {
  // 固定“现在”：2026-12-26 09:30（本地）。
  final now = DateTime(2026, 12, 26, 9, 30);
  final todayMorning = DateTime(2026, 12, 26, 8);
  final todayEvening = DateTime(2026, 12, 26, 20);
  final yesterday = DateTime(2026, 12, 25, 9);
  final tomorrow = DateTime(2026, 12, 27, 10);
  final inTwoDays = DateTime(2026, 12, 28, 10);
  final inThreeDays = DateTime(2026, 12, 29, 18);
  final inFourDays = DateTime(2026, 12, 30, 10);

  group('buildHomeFocusProjection 分层与排序', () {
    test('优先级：等我确认 > 今天到期 > 临近截止；同级截止更早在前', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('near', due: inTwoDays),
        _candidate('today-late', due: todayEvening),
        _candidate('confirm-late', confirm: true, due: inFourDays),
        _candidate('today-early', due: todayMorning),
        _candidate('confirm-soon', confirm: true, due: inThreeDays),
        _candidate('confirm-undated', confirm: true),
      ], now: now);

      expect(p.isNotEmpty, isTrue);
      expect(p.items.map((e) => e.id).toList(), <String>[
        'confirm-soon',
        'confirm-late',
        'confirm-undated',
      ]);
      expect(p.primary!.tier, HomeFocusTier.confirmation);
      expect(p.primary!.chipLabel, '等我确认');
      expect(p.summaries.length, 2);
      expect(
        p.summaries.every((e) => e.tier == HomeFocusTier.confirmation),
        isTrue,
      );

      // 去掉“等我确认”后，“今天”层按截止时间升序（含逾期）。
      final todayOnly = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('near', due: inTwoDays),
        _candidate('today-late', due: todayEvening),
        _candidate('today-early', due: todayMorning),
        _candidate('overdue', due: yesterday),
      ], now: now);
      expect(todayOnly.items.map((e) => e.id).toList(), <String>[
        'overdue',
        'today-early',
        'today-late',
      ]);
      expect(todayOnly.primary!.tier, HomeFocusTier.today);
      expect(todayOnly.primary!.chipLabel, '已逾期 1 天');
      expect(todayOnly.summaries[0].chipLabel, '今天到期');
      expect(todayOnly.summaries[1].chipLabel, '今天到期');
    });

    test('临近截止窗口：未来 1..3 天纳入，第 4 天起不纳入', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('d4', due: inFourDays),
        _candidate('d3', due: inThreeDays),
        _candidate('d1', due: tomorrow),
        _candidate('d2', due: inTwoDays),
        _candidate('future-nodue-nonconfirm'),
      ], now: now);

      expect(p.items.map((e) => e.id).toList(), <String>['d1', 'd2', 'd3']);
      expect(p.primary!.chipLabel, '临近截止');
      expect(p.primary!.dueLabel, '明天 10:00 截止');
      expect(
        p.summaries.every((e) => e.tier == HomeFocusTier.approaching),
        isTrue,
      );

      // 自定义窗口收窄到 1 天。
      final oneDay = buildHomeFocusProjection(
        <HomeFocusCandidate>[
          _candidate('d1', due: tomorrow),
          _candidate('d2', due: inTwoDays),
        ],
        now: now,
        approachingDays: 1,
      );
      expect(oneDay.items.map((e) => e.id).toList(), <String>['d1']);
    });

    test('最多两条摘要；超过的候选项被截断', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('a', due: todayMorning),
        _candidate('b', due: todayEvening),
        _candidate('c', due: tomorrow),
        _candidate('d', due: inTwoDays),
      ], now: now);

      expect(p.primary!.id, 'a');
      expect(p.summaries.map((e) => e.id).toList(), <String>['b', 'c']);
      expect(p.items.length, 3);
      expect(p.items.map((e) => e.id).contains('d'), isFalse);
    });

    test('确定性：同层同截止按稳定 id 升序，与输入顺序无关', () {
      final a = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('c', due: todayMorning),
        _candidate('a', due: todayMorning),
        _candidate('b', due: todayMorning),
      ], now: now);
      final b = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('b', due: todayMorning),
        _candidate('c', due: todayMorning),
        _candidate('a', due: todayMorning),
      ], now: now);

      expect(a.items.map((e) => e.id).toList(), <String>['a', 'b', 'c']);
      expect(b.items.map((e) => e.id).toList(), <String>['a', 'b', 'c']);
    });

    test('已逾期并入“今天”层但排在今天到期之前，并有明确标签', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('today', due: todayMorning),
        _candidate('overdue-2', due: DateTime(2026, 12, 24, 23)),
        _candidate('overdue-1', due: yesterday),
      ], now: now);
      expect(p.items.map((e) => e.id).toList(), <String>[
        'overdue-2',
        'overdue-1',
        'today',
      ]);
      expect(p.items.every((e) => e.tier == HomeFocusTier.today), isTrue);
      expect(p.items[0].chipLabel, '已逾期 2 天');
      expect(p.items[1].chipLabel, '已逾期 1 天');
      expect(p.items[2].chipLabel, '今天到期');
      expect(p.items[2].dueLabel, '今天 08:00 截止');
      // 汇总时“先逾期、再今天”的顺序以截止时间升序保证。
      expect(p.primary!.id, 'overdue-2');
    });

    test('已完成、已忽略、等别人、空标题不进入投影，也不占摘要名额', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('done', due: todayMorning, completed: true),
        _candidate('ignored', due: todayMorning, ignored: true),
        _candidate('waiting', confirm: true, waiting: true),
        _candidate('waiting-due', due: todayMorning, waiting: true),
        _candidate('blank', due: todayMorning, title: '   '),
        _candidate('real-1', due: todayMorning),
        _candidate('real-2', due: todayMorning),
        _candidate('real-3', due: todayMorning),
      ], now: now);

      expect(p.primary!.id, 'real-1');
      expect(p.items.map((e) => e.id).toList(), <String>[
        'real-1',
        'real-2',
        'real-3',
      ]);
    });

    test('既标记等我确认又在等别人的事项不算我的待办', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('both', confirm: true, waiting: true),
      ], now: now);
      expect(p.isEmpty, isTrue);
    });

    test('无候选返回空模型（不出现只有摘要没有主事项）', () {
      expect(
        buildHomeFocusProjection(
          const <HomeFocusCandidate>[],
          now: now,
        ).isEmpty,
        isTrue,
      );

      final noneEligible = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('done', due: todayMorning, completed: true),
        _candidate('far', due: DateTime(2027, 3, 1)),
        _candidate('no-due'),
      ], now: now);
      expect(noneEligible.isEmpty, isTrue);
      expect(noneEligible.primary, isNull);
      expect(noneEligible.summaries, isEmpty);
      expect(noneEligible.items, isEmpty);
    });

    test('只有主事项没有摘要时也正常返回', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('only', due: todayMorning),
      ], now: now);
      expect(p.isNotEmpty, isTrue);
      expect(p.primary!.id, 'only');
      expect(p.summaries, isEmpty);
    });

    test('日期比较按本地日历日，忽略当天具体时刻；跨年/月份仍正确', () {
      final yearEnd = DateTime(2026, 12, 31, 23, 50);
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('new-year', due: DateTime(2027, 1, 1, 0, 5)),
        _candidate('same-day', due: DateTime(2026, 12, 31, 0, 1)),
      ], now: yearEnd);
      expect(p.primary!.id, 'same-day');
      expect(p.primary!.daysFromToday, 0);
      expect(p.summaries.single.id, 'new-year');
      expect(p.summaries.single.daysFromToday, 1);
      expect(p.summaries.single.chipLabel, '临近截止');
      expect(p.summaries.single.dueLabel, '明天 00:05 截止');
    });

    test('截止日期只有日期（00:00）时不显示时间', () {
      final p = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate('date-only', due: DateTime(2026, 12, 29)),
      ], now: now);
      expect(p.primary!.dueLabel, '12月29日截止');
    });
  });

  group('buildHomeFocusCandidates 只消费已加载数据', () {
    List<Map<String, dynamic>> todos() => <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'todo-1',
        'title': '交电费',
        'due_date': '2026-12-26',
        'is_completed': 0,
        'category': '生活',
      },
      <String, dynamic>{
        'id': 'todo-2',
        'title': '已完成待办',
        'due_date': '2026-12-26',
        'is_completed': 1,
      },
      <String, dynamic>{
        'id': 'todo-3',
        'title': '已忽略待办',
        'due_date': '2026-12-26',
        'is_ignored': true,
      },
      <String, dynamic>{
        'id': 'todo-4',
        'title': '被交接代表的来源待办',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'todo-5',
        'title': '远期待办',
        'due_date': '2027-02-01',
      },
      <String, dynamic>{
        'id': 'todo-6',
        'title': '已删除待办',
        'due_date': '2026-12-26',
        'deleted_at': '2026-12-20T10:00:00Z',
      },
      <String, dynamic>{'title': '没有 id 的待办', 'due_date': '2026-12-26'},
    ];

    List<Map<String, dynamic>> handoffs() => <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 'h1',
        'title': '需要我接手的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'offered',
        'source_type': 'manual',
      },
      <String, dynamic>{
        'id': 'h2',
        'title': '来源待办的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'offered',
        'source_type': 'todo',
        'source_id': 'todo-4',
        'due_date': '2026-12-26',
        'note': '记得带证件',
      },
      <String, dynamic>{
        'id': 'h3',
        'title': '我发给别人还没接的',
        'owner_id': 'me',
        'assignee_id': 'dad',
        'status': 'offered',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'h4',
        'title': '我已经接手的',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'accepted',
        'due_date': '2026-12-28',
      },
      <String, dynamic>{
        'id': 'h5',
        'title': '已完成的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'completed',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'h6',
        'title': '别人等别人的',
        'owner_id': 'dad',
        'assignee_id': 'mom',
        'status': 'offered',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'h7',
        'title': '已撤回的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'withdrawn',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'h8',
        'title': '已拒绝的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'declined',
        'due_date': '2026-12-26',
      },
      <String, dynamic>{
        'id': 'h9',
        'title': '已删除的交接',
        'owner_id': 'mom',
        'assignee_id': 'me',
        'status': 'offered',
        'due_date': '2026-12-26',
        'deleted_at': '2026-12-20T10:00:00+08:00',
      },
    ];

    final members = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'mom', 'name': '妈妈'},
      <String, dynamic>{'id': 'me', 'name': '我'},
      <String, dynamic>{'id': 'dad', 'name': '爸爸'},
    ];

    test('归属正确：等我确认/已接手进入候选，等别人与终态不进入', () {
      final list = buildHomeFocusCandidates(
        todos: todos(),
        handoffs: handoffs(),
        myMemberId: 'me',
        members: members,
      );
      final byId = <String, HomeFocusCandidate>{for (final c in list) c.id: c};

      expect(byId.keys.toSet(), <String>{
        'handoff:h1',
        'handoff:h2',
        'handoff:h4',
        'todo:todo-1',
        'todo:todo-2',
        'todo:todo-3',
        'todo:todo-5',
      });

      final h1 = byId['handoff:h1']!;
      expect(h1.requiresMyConfirmation, isTrue);
      expect(h1.source, HomeFocusSource.handoff);
      expect(h1.recordId, 'h1');
      expect(h1.dueAt, isNull);
      expect(h1.subtitle, '来自 妈妈 · 待我接手');

      final h2 = byId['handoff:h2']!;
      expect(h2.requiresMyConfirmation, isTrue);
      expect(h2.note, '记得带证件');
      expect(h2.dueAt, DateTime(2026, 12, 26));

      final h4 = byId['handoff:h4']!;
      expect(h4.requiresMyConfirmation, isFalse);
      expect(h4.source, HomeFocusSource.handoff);
      expect(h4.dueAt, DateTime(2026, 12, 28));

      // 同一件事由“等我确认”的交接代表后，来源待办不重复出现。
      expect(byId.containsKey('todo:todo-4'), isFalse);
      // 没有真实 id 的待办无法直达具体记录，跳过。
      expect(byId.containsKey('todo:'), isFalse);
      // 已删除。
      expect(byId.containsKey('todo:todo-6'), isFalse);
      expect(byId.containsKey('handoff:h9'), isFalse);
    });

    test('投影后主事项是等我确认，其次是今天到期，再次是临近截止', () {
      final projection = buildHomeFocusProjection(
        buildHomeFocusCandidates(
          todos: todos(),
          handoffs: handoffs(),
          myMemberId: 'me',
          members: members,
        ),
        now: now,
      );
      // 同一层“等我确认”里，有截止的 h2 排在无截止的 h1 之前；
      // 摘要依次是 h1（等我确认）、todo-1（今天到期）。
      expect(projection.items.map((e) => e.id).toList(), <String>[
        'handoff:h2',
        'handoff:h1',
        'todo:todo-1',
      ]);
      expect(projection.primary!.tier, HomeFocusTier.confirmation);
      expect(projection.primary!.chipLabel, '等我确认');
      expect(projection.summaries[0].tier, HomeFocusTier.confirmation);
      expect(projection.summaries[1].tier, HomeFocusTier.today);
      expect(projection.summaries[1].chipLabel, '今天到期');
      expect(projection.items.any((e) => e.id == 'todo:todo-2'), isFalse);
      expect(projection.items.any((e) => e.id == 'todo:todo-3'), isFalse);
    });

    test('不知道“我”是谁时不把任何交接算作我的待办', () {
      final list = buildHomeFocusCandidates(
        todos: todos(),
        handoffs: handoffs(),
        myMemberId: '',
        members: members,
      );
      expect(list.any((c) => c.source == HomeFocusSource.handoff), isFalse);
      expect(list.any((c) => c.requiresMyConfirmation), isFalse);
      expect(list.any((c) => c.id == 'todo:todo-1'), isTrue);
    });

    test('todo 的 is_completed/status/is_ignored 与 status 终态被正确识别', () {
      final list = buildHomeFocusCandidates(
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'bool-true',
            'title': 'bool true',
            'is_completed': true,
            'due_date': '2026-12-26',
          },
          <String, dynamic>{
            'id': 'str-done',
            'title': 'str done',
            'status': 'done',
            'due_date': '2026-12-26',
          },
          <String, dynamic>{
            'id': 'status-ignored',
            'title': 'status ignored',
            'status': 'ignored',
            'due_date': '2026-12-26',
          },
          <String, dynamic>{
            'id': 'open',
            'title': 'open',
            'due_date': '2026-12-26',
          },
        ],
        handoffs: const <Map<String, dynamic>>[],
        myMemberId: 'me',
      );
      final byId = <String, HomeFocusCandidate>{for (final c in list) c.id: c};
      expect(byId['todo:bool-true']!.isCompleted, isTrue);
      expect(byId['todo:str-done']!.isCompleted, isTrue);
      expect(byId['todo:status-ignored']!.isIgnored, isTrue);
      expect(byId['todo:open']!.isCompleted, isFalse);
      expect(byId['todo:open']!.isIgnored, isFalse);

      final projection = buildHomeFocusProjection(list, now: now);
      expect(projection.items.map((e) => e.id).toList(), <String>['todo:open']);
    });

    test('接受的交接若没有截止日期，不进入“今天/临近”层', () {
      final list = buildHomeFocusCandidates(
        todos: const <Map<String, dynamic>>[],
        handoffs: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'accepted-undated',
            'title': '已接手但没截止',
            'owner_id': 'mom',
            'assignee_id': 'me',
            'status': 'accepted',
          },
        ],
        myMemberId: 'me',
      );
      expect(list.single.requiresMyConfirmation, isFalse);
      expect(buildHomeFocusProjection(list, now: now).isEmpty, isTrue);
    });
  });

  group('HomeFocusCard 组件', () {
    ThemeData lightTheme() => ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFB5654A)),
    );
    ThemeData darkTheme() => ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFFB5654A),
        brightness: Brightness.dark,
      ),
    );

    Future<List<String>> pumpCard(
      WidgetTester tester, {
      required HomeFocusProjection projection,
      ThemeData? theme,
      double textScale = 1.0,
      double width = 360,
    }) async {
      final taps = <String>[];
      tester.view.physicalSize = Size(width * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme ?? lightTheme(),
          home: MediaQuery(
            data: MediaQueryData(
              size: Size(width, 1400),
              textScaler: TextScaler.linear(textScale),
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: HomeFocusCard(
                  projection: projection,
                  onTap: (item) => taps.add(item.id),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return taps;
    }

    HomeFocusProjection sample() =>
        buildHomeFocusProjection(<HomeFocusCandidate>[
          _candidate(
            'confirm',
            title: '确认妈妈发来的周末买菜交接',
            confirm: true,
            source: HomeFocusSource.handoff,
            subtitle: '来自 妈妈 · 待我接手',
          ),
          _candidate(
            'today',
            title: '今天交电费，并核对上个月账单',
            due: todayEvening,
            subtitle: '待办 · 生活',
          ),
          _candidate(
            'soon',
            title: '准备下周的家庭聚餐菜单',
            due: inTwoDays,
            subtitle: '待办 · 家庭',
          ),
          _candidate('hidden', title: '第四项不应出现', due: inThreeDays),
        ], now: now);

    testWidgets('一条主事项 + 至多两条摘要，点击回调对应事项', (tester) async {
      final taps = await pumpCard(tester, projection: sample());
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('home_focus_primary')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home_focus_summary_0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('home_focus_summary_1')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('home_focus_summary_2')), findsNothing);
      expect(find.text('现在做什么'), findsOneWidget);
      expect(find.text('等我确认'), findsOneWidget);
      expect(find.text('确认妈妈发来的周末买菜交接'), findsOneWidget);
      expect(find.text('今天交电费，并核对上个月账单'), findsOneWidget);
      expect(find.text('准备下周的家庭聚餐菜单'), findsOneWidget);
      expect(find.text('第四项不应出现'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('home_focus_primary')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('home_focus_summary_0')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('home_focus_summary_1')));
      await tester.pump();
      expect(taps, <String>['confirm', 'today', 'soon']);
    });

    testWidgets('空投影不渲染任何内容（没有主事项就没有聚焦卡）', (tester) async {
      await pumpCard(tester, projection: HomeFocusProjection.empty);
      expect(tester.takeException(), isNull);
      expect(find.byType(HomeFocusCard), findsOneWidget);
      expect(find.byKey(const ValueKey('home_focus_primary')), findsNothing);
      expect(find.text('现在做什么'), findsNothing);
    });

    testWidgets('360dp 宽 + 2x 大字号 + 深色主题：长文案换行不溢出', (tester) async {
      final longTitle = '确认妈妈发来的周末采购交接并核对清单里的所有物品与预算金额';
      final projection = buildHomeFocusProjection(<HomeFocusCandidate>[
        _candidate(
          'long-confirm',
          title: longTitle,
          confirm: true,
          source: HomeFocusSource.handoff,
          subtitle: '来自 妈妈 · 待我接手 · 包含较多说明文字',
        ),
        _candidate(
          'long-today',
          title: '今天需要完成一项比较长的待办事项标题用于验证窄屏折行表现',
          due: todayEvening,
          subtitle: '待办 · 生活 · 一个比较长的分类名称',
        ),
        _candidate(
          'long-soon',
          title: '临近截止的另一个长标题用于验证摘要行在大字号下的折行与省略',
          due: inThreeDays,
          subtitle: '待办 · 家庭 · 较长分类',
        ),
      ], now: now);

      await pumpCard(
        tester,
        projection: projection,
        theme: darkTheme(),
        textScale: 2.0,
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_focus_primary')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('home_focus_summary_0')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('home_focus_summary_1')),
        findsOneWidget,
      );
      // 主标题和摘要标题都存在（换行/省略由 Text 处理，不抛溢出异常）。
      expect(find.text(longTitle), findsOneWidget);
      expect(find.textContaining('今天需要完成一项比较长的待办事项标题'), findsOneWidget);
      // 卡片宽度不超过 360dp 可用宽度。
      final cardSize = tester.getSize(find.byType(HomeFocusCard));
      expect(cardSize.width, lessThanOrEqualTo(360));
    });

    testWidgets('浅色主题 360dp 正常字号同样不溢出，且颜色来自主题', (tester) async {
      final theme = lightTheme();
      await pumpCard(tester, projection: sample(), theme: theme);
      expect(tester.takeException(), isNull);
      final material = tester.widget<Material>(
        find
            .descendant(
              of: find.byType(HomeFocusCard),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(material.color, theme.colorScheme.surfaceContainerLow);
      final cardSize = tester.getSize(find.byType(HomeFocusCard));
      expect(cardSize.width, lessThanOrEqualTo(360));
    });
  });

  // 家庭代取卡接入首页焦点：复用 AppState 已同步数据做纯投影，不发网络请求。
  group('家庭代取卡候选（pickupCards）', () {
    Map<String, dynamic> pickup({
      String id = 'pc1',
      String status = 'accepted',
      String owner = 'm2',
      String? assignee = 'me',
      String? pickupBy = '2026-12-26T18:00:00',
      String title = '驿站大件包裹',
      Map<String, dynamic> extra = const <String, dynamic>{},
    }) => <String, dynamic>{
      'id': id,
      'title': title,
      'status': status,
      'owner_id': owner,
      'assignee_id': assignee,
      'pickup_by': pickupBy,
      ...extra,
    };

    test('我接手的 accepted 代取卡：按 pickup_by 进入今天层，可直达记录', () {
      final candidates = buildHomeFocusCandidates(
        todos: const <Map<String, dynamic>>[],
        handoffs: const <Map<String, dynamic>>[],
        myMemberId: 'me',
        pickupCards: <Map<String, dynamic>>[pickup()],
      );
      expect(candidates.length, 1);
      final c = candidates.single;
      expect(c.source, HomeFocusSource.pickup);
      expect(c.id, 'pickup:pc1');
      expect(c.recordId, 'pc1');
      expect(c.title, '驿站大件包裹');
      expect(c.requiresMyConfirmation, isFalse);
      expect(c.subtitle, '家庭代取 · 我已接手，待取件');
      expect(c.dueAt, DateTime(2026, 12, 26, 18));

      final p = buildHomeFocusProjection(candidates, now: now);
      expect(p.primary?.id, 'pickup:pc1');
      expect(p.primary?.tier, HomeFocusTier.today);
      expect(p.primary?.chipLabel, '今天到期');
    });

    test('等我接手 / 等我确认是确认层；远期才到期的 accepted 不进入焦点', () {
      final p = buildHomeFocusProjection(
        buildHomeFocusCandidates(
          todos: const <Map<String, dynamic>>[],
          handoffs: const <Map<String, dynamic>>[],
          myMemberId: 'me',
          pickupCards: <Map<String, dynamic>>[
            pickup(id: 'open', status: 'open', assignee: null, pickupBy: null),
            pickup(
              id: 'mine',
              status: 'picked_up',
              owner: 'me',
              assignee: 'm2',
              title: '待确认的包裹',
            ),
            pickup(
              id: 'far',
              pickupBy: DateTime(2026, 12, 31, 18).toIso8601String(),
            ),
          ],
        ),
        now: now,
      );
      expect(p.items.map((e) => e.id).toList(), <String>[
        'pickup:mine',
        'pickup:open',
      ]);
      expect(p.primary?.source, HomeFocusSource.pickup);
      expect(p.primary?.chipLabel, '等我确认');
      expect(p.primary?.subtitle, '家庭代取 · 家人已取件，待我确认');
      expect(p.summaries.single.subtitle, '家庭代取 · 待我接手');
      expect(p.summaries.single.tier, HomeFocusTier.confirmation);
    });

    test('不是我负责的卡不进入我的焦点：无权限/已关闭/已撤回/已过期/已删除', () {
      final candidates = buildHomeFocusCandidates(
        todos: const <Map<String, dynamic>>[],
        handoffs: const <Map<String, dynamic>>[],
        myMemberId: 'me',
        pickupCards: <Map<String, dynamic>>[
          // 我是货主、别人已接手：这是等别人，不算我的今天事项。
          pickup(id: 'owner-wait', owner: 'me', assignee: 'm2'),
          // 我是货主、还没人接手：也是等别人。
          pickup(id: 'owner-open', status: 'open', owner: 'me', assignee: null),
          // 与我无关的公开卡，且服务端明确没给我接手权限。
          pickup(
            id: 'no-perm',
            status: 'open',
            owner: 'm3',
            assignee: null,
            extra: <String, dynamic>{'can_accept': false},
          ),
          pickup(
            id: 'can-accept',
            status: 'open',
            owner: 'm3',
            assignee: null,
            extra: <String, dynamic>{'can_accept': true},
          ),
          pickup(id: 'closed', status: 'closed'),
          pickup(id: 'withdrawn', status: 'withdrawn'),
          pickup(id: 'expired', status: 'expired'),
          pickup(
            id: 'deleted',
            extra: <String, dynamic>{'deleted_at': '2026-12-25T00:00:00Z'},
          ),
          pickup(id: 'mine-picked', status: 'picked_up', owner: 'm2'),
        ],
      );
      expect(candidates.map((e) => e.id).toList(), <String>[
        'pickup:can-accept',
      ]);
      expect(candidates.single.requiresMyConfirmation, isTrue);

      // 没有身份信息时不猜归属。
      expect(
        buildHomeFocusCandidates(
          todos: const <Map<String, dynamic>>[],
          handoffs: const <Map<String, dynamic>>[],
          myMemberId: null,
          pickupCards: <Map<String, dynamic>>[pickup()],
        ),
        isEmpty,
      );
    });

    test('标题疑似含取件凭证时用通用标题，凭证不进入首页焦点', () {
      final candidates = buildHomeFocusCandidates(
        todos: const <Map<String, dynamic>>[],
        handoffs: const <Map<String, dynamic>>[],
        myMemberId: 'me',
        pickupCards: <Map<String, dynamic>>[
          pickup(id: 'secret', title: '取件码 123456 菜鸟驿站'),
          pickup(id: 'blank', title: '   '),
        ],
      );
      expect(candidates.map((e) => e.title).toList(), <String>['代取包裹', '代取包裹']);
    });
  });
}
