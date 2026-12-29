// v2.3 §10.4 学生人群功能验收：
//  - PopulationStore 本机分成员/分账号隔离、CRUD 与持久化；
//  - 错题本间隔复习、到期提醒进入「需要留意」；
//  - 考试日程与作业复合指令解析、预览与确认添加；
//  - 本人空课表不显示家人课程（本人课程/统一日程过滤）；
//  - 课程资料库 / 错题本 / 考试日程页面 smoke 与作业页入口。

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/homework_page.dart';
import 'package:lifeos_app/pages/life_planner/course_materials_page.dart';
import 'package:lifeos_app/pages/life_planner/life_planner_page.dart';
import 'package:lifeos_app/pages/life_planner/mistake_book_page.dart';
import 'package:lifeos_app/pages/life_planner/student_schedule_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/life_planner_service.dart';
import 'package:lifeos_app/services/population_store.dart';
import 'package:lifeos_app/utils/feature_catalog.dart';
import 'package:lifeos_app/utils/population_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StudentFakeState extends AppState {
  _StudentFakeState({String memberId = 'stuA'}) {
    serverUrl = '';
    apiKey = '';
    currentMember = <String, dynamic>{
      'id': memberId,
      'name': '我',
      'role': 'member',
    };
  }

  final List<(String, Map<String, dynamic>)> upserts =
      <(String, Map<String, dynamic>)>[];
  final List<Map<String, dynamic>> examsAdded = <Map<String, dynamic>>[];

  void switchMember(String id) {
    currentMember = <String, dynamic>{
      'id': id,
      'name': '我',
      'role': 'member',
    };
    notifyListeners();
  }

  void switchScope(String scopeKey) {
    accountScopeKey = scopeKey;
    notifyListeners();
  }

  @override
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    if (resource == 'homework') {
      homework = <Map<String, dynamic>>[
        ...homework,
        Map<String, dynamic>.from(row),
      ];
    }
    notifyListeners();
  }

  @override
  Future<void> addExam({
    required String name,
    required String examDate,
    String notes = '',
  }) async {
    final row = <String, dynamic>{
      'id': 'exam-${examsAdded.length + 1}',
      'name': name,
      'exam_date': examDate,
      'notes': notes,
      'owner_id': currentMember?['id'],
    };
    examsAdded.add(row);
    exams = <Map<String, dynamic>>[...exams, row];
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {
    if (resource == 'homework') {
      homework = homework
          .where((e) => (e['id'] ?? '').toString() != id)
          .toList(growable: false);
      notifyListeners();
    }
  }

  @override
  Future<void> syncAll() async {}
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

  group('PopulationStore 本机分成员/分账号存储', () {
    test('CRUD、持久化、切换成员与账号分区互不可见', () async {
      final s = _StudentFakeState(memberId: 'stuA');
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();

      final added = await store.add(
        PopulationStore.collectionCourseMaterials,
        <String, dynamic>{
          'title': '高数课件',
          'kind': 'link',
          'course_id': 'c1',
          'course_name': '数学',
          'content': 'https://example.com/a',
        },
      );
      expect(added['id'], isNotEmpty);
      expect(added['owner_id'], 'stuA');
      expect(store.items(PopulationStore.collectionCourseMaterials), hasLength(1));

      await store.update(
        PopulationStore.collectionCourseMaterials,
        added['id'].toString(),
        <String, dynamic>{'note': '重点'},
      );
      expect(
        store.byId(
          PopulationStore.collectionCourseMaterials,
          added['id'].toString(),
        )!['note'],
        '重点',
      );

      final prefs = await SharedPreferences.getInstance();
      expect(store.storageKey, startsWith(PopulationStore.prefsKeyPrefix));
      expect(prefs.getString(store.storageKey), contains('高数课件'));

      // 同成员新实例可读回。
      final store2 = PopulationStore(s);
      addTearDown(store2.dispose);
      await store2.ensureLoaded();
      expect(
        store2.items(PopulationStore.collectionCourseMaterials).single['title'],
        '高数课件',
      );

      // 切换成员：清空并只看到 B 的数据。
      s.switchMember('stuB');
      await Future<void>.delayed(Duration.zero);
      await store.ensureLoaded();
      expect(store.memberId, 'stuB');
      expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
      await store.add(PopulationStore.collectionCourseMaterials, <String, dynamic>{
        'title': 'B 的资料',
        'kind': 'note',
        'content': '只属于 B',
      });
      expect(
        store.items(PopulationStore.collectionCourseMaterials).single['title'],
        'B 的资料',
      );

      // 切回 A：A 的数据仍在，不混入 B。
      s.switchMember('stuA');
      await Future<void>.delayed(Duration.zero);
      await store.ensureLoaded();
      final aItems = store.items(PopulationStore.collectionCourseMaterials);
      expect(aItems, hasLength(1));
      expect(aItems.single['title'], '高数课件');

      // 切换账号分区：同一成员在不同账号下互不可见。
      s.switchScope('http://srv.example|inst1|stuA');
      await Future<void>.delayed(Duration.zero);
      await store.ensureLoaded();
      expect(store.scopeId, isNotEmpty);
      expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
      await store.add(PopulationStore.collectionCourseMaterials, <String, dynamic>{
        'title': '另一个账号的资料',
        'kind': 'note',
        'content': '账号隔离',
      });
      expect(
        store.items(PopulationStore.collectionCourseMaterials).single['title'],
        '另一个账号的资料',
      );

      s.switchScope('');
      await Future<void>.delayed(Duration.zero);
      await store.ensureLoaded();
      expect(
        store.items(PopulationStore.collectionCourseMaterials).single['title'],
        '高数课件',
      );

      // 删除。
      await store.remove(
        PopulationStore.collectionCourseMaterials,
        added['id'].toString(),
      );
      expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
    });

    test('成员 id / 账号 id 含特殊字符时落安全 key，空值落 local', () {
      expect(
        PopulationStore.storageKeyFor(scopeId: '', memberId: ''),
        'pop_v1_local_local',
      );
      expect(
        PopulationStore.storageKeyFor(scopeId: 'a b/c', memberId: 'm#1'),
        'pop_v1_a_b_c_m_1',
      );
    });
  });

  group('错题本纯逻辑与提醒', () {
    test('间隔复习 1/2/4/7/15 天、到期判断、掌握状态与需要留意', () {
      final now = DateTime(2026, 12, 21, 9);
      expect(nextMistakeReviewDate(0, now), DateTime(2026, 12, 22));
      expect(nextMistakeReviewDate(1, now), DateTime(2026, 12, 23));
      expect(nextMistakeReviewDate(2, now), DateTime(2026, 12, 25));
      expect(nextMistakeReviewDate(4, now), DateTime(2027, 1, 5));

      final row = <String, dynamic>{
        'id': 'm1',
        'subject': '数学',
        'question': '求极限',
        'mastery': kMistakeMasteryPending,
        'review_stage': 0,
        'review_date': '2026-12-21',
      };
      expect(mistakeIsDue(row, now), isTrue);
      expect(mistakeIsDue(<String, dynamic>{...row, 'review_date': '2026-12-22'}, now), isFalse);

      final advanced = advanceMistakeReview(row, now: now);
      expect(advanced['review_stage'], 1);
      expect(advanced['review_date'], '2026-12-23');
      expect(advanced['mastery'], kMistakeMasteryPending);

      final mastered = advanceMistakeReview(row, now: now, mastered: true);
      expect(mastered['mastery'], kMistakeMasteryMastered);
      expect(mistakeIsDue(mastered, now), isFalse);

      final reopened = reopenMistake(mastered, now);
      expect(reopened['mastery'], kMistakeMasteryPending);
      expect(mistakeIsDue(reopened, now), isTrue);

      final counts = mistakeCounts(
        <Map<String, dynamic>>[
          row,
          <String, dynamic>{...row, 'id': 'm2', 'review_date': '2026-12-30'},
          <String, dynamic>{...row, 'id': 'm3', 'mastery': 'mastered'},
        ],
        now,
      );
      expect(counts['all'], 3);
      expect(counts['pending'], 2);
      expect(counts['mastered'], 1);
      expect(counts['due'], 1);

      final hints = buildPopulationHints(
        now: now,
        mistakes: <Map<String, dynamic>>[
          row,
          <String, dynamic>{...row, 'id': 'm2', 'review_date': '2026-12-30'},
        ],
      );
      expect(
        hints.any((h) => h.kind == 'mistake' && h.text.contains('1 道到期待复习')),
        isTrue,
      );

      final combined = LifePlannerService.proactiveHints(
        now: now,
        mistakes: <Map<String, dynamic>>[row],
      );
      expect(combined.any((h) => h.kind == 'mistake'), isTrue);
    });
  });

  group('考试日程与作业复合指令', () {
    test('「明天交数学作业和英语单词」解析为两项并继承日期/匹配课程', () {
      final now = DateTime(2026, 12, 21, 9); // 周一
      final drafts = parseCompoundTasks(
        '明天交数学作业和英语单词',
        now: now,
        courses: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'c1', 'name': '数学', 'owner_id': 'stuA'},
        ],
      );
      expect(drafts, hasLength(2));
      expect(drafts[0].title, '数学作业');
      expect(drafts[0].subject, '数学');
      expect(drafts[0].courseId, 'c1');
      expect(drafts[0].dueDate, '2026-12-22');
      expect(drafts[0].kind, 'homework');
      expect(drafts[1].title, '英语单词');
      expect(drafts[1].subject, '英语');
      expect(drafts[1].courseId, isEmpty);
      expect(drafts[1].dueDate, '2026-12-22');
    });

    test('考试关键词、周几/下周几、具体时刻与多行粘贴', () {
      final now = DateTime(2026, 12, 21, 9); // 周一
      final drafts = parseCompoundTasks(
        '下周三高数考试\n周五 14:30 交物理实验报告；12月31日前完成英语听力',
        now: now,
      );
      expect(drafts, hasLength(3));
      expect(drafts[0].kind, 'exam');
      expect(drafts[0].title, '高数考试');
      expect(drafts[0].subject, '高数');
      expect(drafts[0].dueDate, '2026-12-30');
      expect(drafts[1].kind, 'homework');
      expect(drafts[1].subject, '物理');
      expect(drafts[1].dueDate, '2026-12-25');
      expect(drafts[1].dueTime, '14:30');
      expect(drafts[1].title, '物理实验报告');
      expect(drafts[2].dueDate, '2026-12-31');
      expect(drafts[2].subject, '英语');

      final examNoDate = parseCompoundTasks('高数考试', now: now);
      expect(examNoDate.single.kind, 'exam');
      expect(examNoDate.single.needsDate, isTrue);
    });

    test('统一日程只含本人考试/作业，不使用家人课程名', () {
      final now = DateTime(2026, 12, 21, 9);
      final entries = buildStudentScheduleEntries(
        exams: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'e1',
            'name': '我的四级',
            'exam_date': '2026-12-25',
            'owner_id': 'stuA',
          },
          <String, dynamic>{
            'id': 'e2',
            'name': '家人的考试',
            'exam_date': '2026-12-26',
            'owner_id': 'stuB',
          },
        ],
        homework: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'h1',
            'title': '我的作业',
            'course_id': 'cB',
            'due_date': '2026-12-24',
            'submit_status': 'pending',
            'owner_id': 'stuA',
          },
          <String, dynamic>{
            'id': 'h2',
            'title': '家人的作业',
            'course_id': 'cB',
            'due_date': '2026-12-24',
            'submit_status': 'pending',
            'owner_id': 'stuB',
          },
        ],
        courses: <Map<String, dynamic>>[
          <String, dynamic>{'id': 'cA', 'name': '我的数学', 'owner_id': 'stuA'},
          <String, dynamic>{'id': 'cB', 'name': '家人的英语', 'owner_id': 'stuB'},
        ],
        now: now,
        myId: 'stuA',
      );
      final titles = entries.map((e) => e.title).toList();
      expect(titles, containsAll(<String>['我的四级', '我的作业']));
      expect(titles, isNot(contains('家人的考试')));
      expect(titles, isNot(contains('家人的作业')));
      expect(entries.firstWhere((e) => e.title == '我的作业').courseName, isEmpty);
    });

    test('本人空课表不显示家人课程（myCourses 与 scheduleIsMyCourse 口径）', () {
      final s = _StudentFakeState(memberId: 'stuA');
      addTearDown(s.dispose);
      s.courses = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'cB', 'name': '家人的英语', 'owner_id': 'stuB'},
      ];
      expect(s.myCourses, isEmpty);
      expect(populationIsOwnCourse(s.courses.single, 'stuA'), isFalse);
      s.courses = <Map<String, dynamic>>[
        ...s.courses,
        <String, dynamic>{'id': 'cA', 'name': '我的数学', 'owner_id': 'stuA'},
      ];
      expect(s.myCourses.map((c) => c['id']).toList(), <String>['cA']);
      expect(populationIsOwnCourse(s.courses.first, 'stuA'), isFalse);
      s.switchMember('stuB');
      expect(s.myCourses.map((c) => c['id']).toList(), <String>['cB']);
    });
  });

  group('页面 smoke 与确认写入', () {
    testWidgets('课程资料库：列表、按类型筛选、搜索', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState();
      addTearDown(s.dispose);
      s.courses = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': '数学', 'owner_id': 'stuA'},
      ];
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await store.add(PopulationStore.collectionCourseMaterials, <String, dynamic>{
        'title': '高数课件',
        'kind': 'link',
        'course_id': 'c1',
        'course_name': '数学',
        'content': 'https://example.com/a',
      });
      await store.add(PopulationStore.collectionCourseMaterials, <String, dynamic>{
        'title': '线代笔记',
        'kind': 'note',
        'content': '矩阵可逆',
      });
      await tester.pumpWidget(
        MaterialApp(home: CourseMaterialsPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('course-materials-page')), findsOneWidget);
      expect(find.text('高数课件'), findsOneWidget);
      expect(find.text('线代笔记'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('course-materials-kind-note')));
      await tester.pumpAndSettle();
      expect(find.text('线代笔记'), findsOneWidget);
      expect(find.text('高数课件'), findsNothing);

      await tester.enterText(
        find.byKey(const ValueKey('course-materials-search')),
        '矩阵',
      );
      await tester.pumpAndSettle();
      expect(find.text('线代笔记'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('T22 课程资料库：空态、新增/编辑取消 3 次无黑屏无异常再保存、筛选清空与切号隔离', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState(memberId: 'stuA');
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();

      await tester.pumpWidget(
        MaterialApp(home: CourseMaterialsPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();

      // 空态只显示主按钮和本机说明，隐藏同义 FAB 和搜索栏
      expect(find.byKey(const ValueKey('course-materials-add-first')), findsOneWidget);
      expect(find.byKey(const ValueKey('course-materials-add')), findsNothing);
      expect(find.byKey(const ValueKey('course-materials-search')), findsNothing);
      expect(find.textContaining('仅保存在本人这台设备'), findsOneWidget);

      // 连续 3 次新增→填标题→点取消：无类型异常、无写入、仍在资料库页
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byKey(const ValueKey('course-materials-add-first')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('course-material-form-title')),
          '未保存标题$i',
        );
        await tester.tap(find.byKey(const ValueKey('course-material-form-cancel')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('course-materials-page')), findsOneWidget);
        expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
      }

      // 正式新增保存一次
      await tester.tap(find.byKey(const ValueKey('course-materials-add-first')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('course-material-form-title')),
        '高数复习链接',
      );
      await tester.enterText(
        find.byKey(const ValueKey('course-material-form-content')),
        'https://example.com/math',
      );
      await tester.tap(find.byKey(const ValueKey('course-material-form-save')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(store.items(PopulationStore.collectionCourseMaterials), hasLength(1));
      expect(find.text('高数复习链接'), findsOneWidget);
      // 无课程时不显示课程筛选下拉框
      expect(find.byKey(const ValueKey('course-materials-course-filter')), findsNothing);

      // 编辑后点取消：原资料不变，无异常
      final id = store.items(PopulationStore.collectionCourseMaterials).single['id'].toString();
      await tester.tap(find.byKey(ValueKey('course-material-edit-$id')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('course-material-form-title')),
        '改坏的标题',
      );
      await tester.tap(find.byKey(const ValueKey('course-material-form-cancel')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('高数复习链接'), findsOneWidget);

      // 筛选无结果 → 显示清空筛选按钮
      await tester.enterText(
        find.byKey(const ValueKey('course-materials-search')),
        '不存在的关键词',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('course-materials-clear-filters')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('course-materials-clear-filters')));
      await tester.pumpAndSettle();
      expect(find.text('高数复习链接'), findsOneWidget);

      // 打开表单期间切换成员：自动关闭旧表单且不能写入新成员
      await tester.tap(find.byKey(const ValueKey('course-materials-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('course-material-form-title')), findsOneWidget);
      s.switchMember('stuB');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('course-material-form-title')), findsNothing);
      expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
    });

    testWidgets('错题本：到期显示、完成一次复习、标记已掌握', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await store.add(PopulationStore.collectionMistakes, <String, dynamic>{
        'subject': '数学',
        'question': '求极限',
        'wrong_answer': '0',
        'reason': '粗心',
        'correct_answer': '1',
        'tags': <String>['极限'],
        'mastery': 'pending',
        'review_stage': 0,
        'review_date': popYmd(DateTime.now()),
      });
      await tester.pumpWidget(
        MaterialApp(home: MistakeBookPage(state: s, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mistake-book-page')), findsOneWidget);
      expect(find.text('求极限'), findsOneWidget);
      expect(find.text('今日需复习'), findsOneWidget);
      final id = store.items(PopulationStore.collectionMistakes).single['id']
          .toString();
      await tester.tap(find.byKey(ValueKey('mistake-review-$id')));
      await tester.pumpAndSettle();
      expect(
        store
            .byId(PopulationStore.collectionMistakes, id)!['review_stage'],
        1,
      );
      await tester.tap(find.byKey(ValueKey('mistake-mastery-toggle-$id')));
      await tester.pumpAndSettle();
      expect(
        store.byId(PopulationStore.collectionMistakes, id)!['mastery'],
        kMistakeMasteryMastered,
      );
      expect(find.text('已掌握'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('考试日程与作业指令：复合指令预览并确认添加，隐藏家人课程/考试', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState();
      addTearDown(s.dispose);
      final today = DateTime.now();
      s.courses = <Map<String, dynamic>>[
        <String, dynamic>{'id': 'c1', 'name': '数学', 'owner_id': 'stuA'},
        <String, dynamic>{'id': 'c2', 'name': '家人课程', 'owner_id': 'stuB'},
      ];
      s.exams = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'e1',
          'name': '我的考试',
          'exam_date': popYmd(today.add(const Duration(days: 5))),
          'owner_id': 'stuA',
        },
        <String, dynamic>{
          'id': 'e2',
          'name': '家人考试',
          'exam_date': popYmd(today.add(const Duration(days: 5))),
          'owner_id': 'stuB',
        },
      ];
      await tester.pumpWidget(MaterialApp(home: StudentSchedulePage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('student-schedule-page')), findsOneWidget);
      expect(find.text('我的考试'), findsOneWidget);
      expect(find.text('家人考试'), findsNothing);
      expect(find.text('家人课程'), findsNothing);

      await tester.enterText(
        find.byKey(const ValueKey('schedule-compound-input')),
        '明天交数学作业和英语单词\n后天高数考试',
      );
      await tester.tap(find.byKey(const ValueKey('schedule-compound-parse')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('compound-preview-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('compound-preview-2')), findsOneWidget);
      expect(find.text('数学作业'), findsWidgets);
      expect(find.text('高数考试'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('schedule-compound-confirm')));
      await tester.pumpAndSettle();
      final hw = s.upserts.where((e) => e.$1 == 'homework').toList();
      expect(hw, hasLength(2));
      expect(hw[0].$2['course_id'], 'c1');
      expect(hw[0].$2['owner_id'], 'stuA');
      expect(hw[0].$2['submit_status'], 'pending');
      expect(hw[0].$2['due_date'], popYmd(today.add(const Duration(days: 1))));
      expect(s.examsAdded, hasLength(1));
      expect(s.examsAdded.single['name'], '高数考试');
      expect(
        s.examsAdded.single['exam_date'],
        popYmd(today.add(const Duration(days: 2))),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('生活规划中心：新入口与错题到期提示进入需要留意', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState();
      addTearDown(s.dispose);
      final store = PopulationStore(s);
      addTearDown(store.dispose);
      await store.ensureLoaded();
      await store.add(PopulationStore.collectionMistakes, <String, dynamic>{
        'subject': '数学',
        'question': '极限',
        'mastery': 'pending',
        'review_date': popYmd(DateTime.now()),
      });
      final svc = LifePlannerService(s, prefsLoader: () async => null);
      addTearDown(svc.dispose);
      await tester.pumpWidget(
        MaterialApp(home: LifePlannerPage(state: s, service: svc, store: store)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('life-planner-hints')), findsOneWidget);
      expect(find.textContaining('错题本有 1 道到期待复习'), findsOneWidget);
      for (final label in const <String>[
        '课程资料库',
        '错题本',
        '考试日程与作业指令',
        '工作与提醒',
        '到期交接',
      ]) {
        expect(
          find.text(label, skipOffstage: false),
          findsWidgets,
          reason: '生活规划中心缺少入口 $label',
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('作业页提供课程资料库/错题本/考试日程入口', (tester) async {
      _tallViewport(tester);
      final s = _StudentFakeState();
      addTearDown(s.dispose);
      await tester.pumpWidget(MaterialApp(home: HomeworkPage(state: s)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('homework-open-course-materials')), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-open-mistake-book')), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-open-student-schedule')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  test('功能目录：学生人群条目带角色/前置条件/关键词', () {
    final cm = FeatureCatalog.byKey('course_materials');
    expect(cm, isNotNull);
    expect(cm!.label, '课程资料库');
    expect(cm.appliesTo(FeatureRoles.student), isTrue);
    expect(cm.appliesTo(FeatureRoles.family), isFalse);
    expect(cm.requirement, isNotEmpty);
    final mb = FeatureCatalog.byKey('mistake_book');
    expect(mb, isNotNull);
    expect(mb!.label, '错题本');
    expect(mb.appliesTo(FeatureRoles.student), isTrue);
    expect(mb.keywords, contains('待复习'));
    final ss = FeatureCatalog.byKey('student_schedule');
    expect(ss, isNotNull);
    expect(ss!.label, '考试日程与作业指令');
    expect(ss.keywords, contains('复合指令'));
    expect(
      FeatureCatalog.forRole(FeatureRoles.family).any((i) => i.key == 'mistake_book'),
      isFalse,
    );
  });

  test('JSON 持久化形状可容错（坏 JSON 回退空数据）', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'pop_v1_local_stuA': '{not json',
    });
    final s = _StudentFakeState(memberId: 'stuA');
    addTearDown(s.dispose);
    final store = PopulationStore(s);
    addTearDown(store.dispose);
    await store.ensureLoaded();
    expect(store.items(PopulationStore.collectionCourseMaterials), isEmpty);
    expect(
      jsonDecode(jsonEncode(<String, dynamic>{'ok': true})),
      isA<Map<String, dynamic>>(),
    );
  });
}
