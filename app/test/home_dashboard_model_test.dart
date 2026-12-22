// 首页 v1.7 纯函数测试：高度预算 / 零值 / 数据不足 / 数据过多 / 分人数据 /
// 场景快捷动作 / home_json 偏好容错 / 家庭动态。
//
// 运行：flutter test --no-pub test/home_dashboard_model_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';

/// 仅包含 dashboard 模型读取的字段；不依赖 Flutter 与真实 AppState。
class _FakeState {
  Map<String, dynamic>? currentMember;
  Map<String, dynamic>? memberSettings;
  List<Map<String, dynamic>> transactions = [];
  List<Map<String, dynamic>> budgets = [];
  List<Map<String, dynamic>> courses = [];
  String? termStartDate;
  String? sceneMode;
  List<Map<String, dynamic>> todos = [];
  List<Map<String, dynamic>> exams = [];
  List<Map<String, dynamic>> homework = [];
  List<Map<String, dynamic>> packages = [];
  List<Map<String, dynamic>> taskHandoffs = [];
  List<Map<String, dynamic>> subscriptions = [];
  List<Map<String, dynamic>> messages = [];
  List<Map<String, dynamic>> shopping = [];
  List<Map<String, dynamic>> familyPhotos = [];
  List<Map<String, dynamic>> tripMemories = [];
  int pendingOutboxCount = 0;
  int failedOutboxCount = 0;
}

DateTime _now() => DateTime(2026, 12, 20, 9, 0); // 周日

void main() {
  group('高度预算（360×800 首屏 ≤ 690dp，可用视口 710）', () {
    test('360 宽标准字号：默认 8 卡 614 + 间距 42 + 留白 16 = 672，一屏不滚动', () {
      const present = <HomeCard>{
        HomeCard.date,
        HomeCard.weather,
        HomeCard.metrics,
        HomeCard.oil,
        HomeCard.ai,
        HomeCard.today,
        HomeCard.quick,
        HomeCard.briefing,
      };
      final layout = HomeDashboardLayout.compute(
        width: 360,
        textScale: 1.0,
        prefs: HomeDashboardPrefs.defaults,
        presentCards: present,
      );
      expect(layout.adaptive, isFalse);
      expect(layout.visibleCards, HomeDashboardPrefs.defaults.order);
      expect(layout.heightOf(HomeCard.date), 56);
      expect(layout.heightOf(HomeCard.weather), 78);
      expect(layout.heightOf(HomeCard.metrics), 66, reason: '预算卡默认 S 档');
      expect(layout.heightOf(HomeCard.oil), 48);
      expect(layout.heightOf(HomeCard.ai), 90);
      expect(layout.heightOf(HomeCard.today), 168);
      expect(layout.heightOf(HomeCard.quick), 56);
      expect(layout.heightOf(HomeCard.briefing), 52);
      expect(layout.gap, 6);
      expect(layout.outerVerticalPadding, 16);
      expect(layout.contentHeight, 656);
      expect(layout.totalHeight, 672);
      expect(layout.totalHeight, lessThanOrEqualTo(HomeDashboardBudget.totalBudget));
      // 672dp 总预算 + 状态栏 24 + 导航栏 66 = 762 ≤ 800，首屏仍不滚动。
      expect(layout.totalHeight + 24 + 66, lessThanOrEqualTo(800));
      expect(layout.fitsBudget, isTrue);
      // R1 修复：估算放得下也不锁死滚动；默认摘要行数仍受控。
      expect(layout.scrollEnabled, isTrue);
      expect(layout.scheduleRows, 3);
      expect(layout.reminderRows, 2);
      expect(layout.familyRows, 2);
      expect(layout.oneScreen, isTrue);
      expect(layout.sizeOf(HomeCard.metrics), HomeCardSizes.s);
      expect(layout.sizeOf(HomeCard.weather), HomeCardSizes.m);
    });

    test('按需卡片（提醒/家庭）不在默认预设中；自定义只留核心卡时总高更小', () {
      final layout = HomeDashboardLayout.compute(
        width: 360,
        presentCards: const {
          HomeCard.date,
          HomeCard.weather,
          HomeCard.metrics,
          HomeCard.oil,
          HomeCard.ai,
          HomeCard.today,
          HomeCard.quick,
          HomeCard.briefing,
        },
      );
      expect(layout.visibleCards, isNot(contains(HomeCard.reminders)));
      expect(layout.visibleCards, isNot(contains(HomeCard.family)));
      expect(layout.totalHeight, 672);
      expect(layout.fitsBudget, isTrue);

      final slim = HomeDashboardPrefs(
        order: const <HomeCard>[
          HomeCard.date,
          HomeCard.metrics,
          HomeCard.today,
          HomeCard.quick,
          HomeCard.briefing,
        ],
        hidden: const <HomeCard>{},
        pinned: const <HomeCard>{},
      );
      final slimLayout = HomeDashboardLayout.compute(
        width: 360,
        prefs: slim,
        presentCards: const {
          HomeCard.date,
          HomeCard.metrics,
          HomeCard.today,
          HomeCard.quick,
          HomeCard.briefing,
        },
      );
      expect(slimLayout.totalHeight, 438);
      expect(slimLayout.fitsBudget, isTrue);
    });

    test('每卡 S/M/L 尺寸高度生效：调大预算卡会超出一屏并允许滚动', () {
      final big = HomeDashboardPrefs(
        order: HomeDashboardPrefs.defaults.order,
        hidden: const <HomeCard>{},
        pinned: const <HomeCard>{},
        sizes: const <String, String>{'metrics': 'L'},
      );
      final layout = HomeDashboardLayout.compute(
        width: 360,
        prefs: big,
        presentCards: HomeDashboardPrefs.defaults.order.toSet(),
      );
      expect(layout.sizeOf(HomeCard.metrics), HomeCardSizes.l);
      expect(layout.heightOf(HomeCard.metrics), 250);
      expect(layout.fitsBudget, isFalse);
      expect(layout.scrollEnabled, isTrue);
      expect(layout.oneScreen, isFalse);
    });

    test('小屏（320dp）切换自适应：两列、自然增高、可滚动且不裁剪', () {
      final layout = HomeDashboardLayout.compute(width: 320);
      expect(layout.adaptive, isTrue);
      expect(layout.compactWidth, isTrue);
      expect(layout.metricColumns, 2);
      expect(layout.quickColumns, 2);
      expect(layout.scheduleRows, 2);
      expect(layout.familyRows, 1);
      expect(layout.scrollEnabled, isTrue);
      expect(layout.totalHeight, greaterThan(690));
      for (final c in layout.visibleCards) {
        expect(layout.heightOf(c), isNotNull);
        expect(layout.heightOf(c) > 0, isTrue);
      }
    });

    test('大字体（1.3）与舒适密度：可滚动，高度随字号/密度增长', () {
      final normal = HomeDashboardLayout.compute(width: 360);
      final big = HomeDashboardLayout.compute(
        width: 360,
        textScale: 1.3,
      );
      expect(big.adaptive, isTrue);
      expect(big.largeText, isTrue);
      expect(big.scrollEnabled, isTrue);
      expect(big.totalHeight, greaterThan(normal.totalHeight));
      expect(big.quickColumns, 2);
      expect(big.metricColumns, 2);

      final comfy = HomeDashboardLayout.compute(
        width: 360,
        prefs: HomeDashboardPrefs(
          order: HomeDashboardPrefs.defaults.order,
          hidden: const {},
          pinned: const {},
          density: 'comfortable',
        ),
      );
      expect(comfy.comfortable, isTrue);
      expect(comfy.adaptive, isTrue);
      expect(comfy.scrollEnabled, isTrue);
      expect(comfy.gap, 10);
      expect(comfy.totalHeight, greaterThan(normal.totalHeight));
    });

    test('极大字体 1.6 也能完整容纳（不溢出：高度按 sf 增长）', () {
      final l = HomeDashboardLayout.compute(width: 360, textScale: 1.6);
      expect(l.familyRows, 1);
      expect(l.reminderRows, 1);
      expect(l.scheduleRows, 2);
      expect(l.quickColumns, 2);
      // v1.7.1 自适应公式：今日安排 = 卡头 34×sf + 2 行 ×54×sf（sf=1.6）。
      expect(l.heightOf(HomeCard.today),
          greaterThanOrEqualTo(34 * 1.6 + 2 * 54 * 1.6));
    });
  });

  group('home_json 偏好容错', () {
    test('null / 空串 / 坏 JSON / 非对象：回退默认', () {
      for (final raw in <String?>[null, '', '   ', '{bad json', '[]', '123', '"x"', '{}']) {
        final p = HomeDashboardPrefs.fromJsonString(raw);
        expect(
          p.visibleOrder(present: HomeCard.values.toSet()),
          HomeDashboardPrefs.defaults.order,
        );
        expect(p.density, 'compact');
        expect(p.showFamilyOnHome, isTrue);
      }
    });

    test('只给部分 order：缺失的默认预设卡片按默认顺序补在末尾；未知 id 忽略；重复去重', () {
      final p = HomeDashboardPrefs.fromJsonString(
        '{"order":["briefing","unknown","briefing","family"]}',
      );
      final order = p.visibleOrder(present: HomeCard.values.toSet());
      expect(order.take(2).toList(), [HomeCard.briefing, HomeCard.family]);
      expect(order.sublist(2), [
        HomeCard.date,
        HomeCard.weather,
        HomeCard.metrics,
        HomeCard.oil,
        HomeCard.ai,
        HomeCard.today,
        HomeCard.quick,
      ]);
      expect(order.toSet(), {
        ...HomeDashboardPrefs.defaults.order,
        HomeCard.family,
      });
    });

    test('隐藏：hidden 生效，但快捷动作永不被隐藏', () {
      final p = HomeDashboardPrefs.fromJsonString(
        '{"hidden":["date","quick","bogus"]}',
      );
      final order = p.visibleOrder(present: HomeCard.values.toSet());
      expect(order, isNot(contains(HomeCard.date)));
      expect(order, contains(HomeCard.quick));
      // 没有规则表明隐藏 date 会连带隐藏其它卡片：未列出的卡片保持可见。
      expect(order, contains(HomeCard.briefing));
      expect(order, contains(HomeCard.weather));
      // 按需模块（reminders/family）不在默认预设里，需要用户显式添加。
      expect(order, isNot(contains(HomeCard.reminders)));
    });

    test('固定：pinned 字段（字符串/数组）稳定置顶，其余保持顺序', () {
      final p1 = HomeDashboardPrefs.fromJsonString(
        '{"order":["date","metrics","today","quick","reminders","family","briefing"],'
        '"pinned":["reminders","family"]}',
      );
      final o1 = p1.visibleOrder(present: HomeCard.values.toSet());
      expect(o1.take(2).toList(), [HomeCard.reminders, HomeCard.family]);
      expect(o1.skip(2).toList(), [
        HomeCard.date,
        HomeCard.metrics,
        HomeCard.today,
        HomeCard.quick,
        HomeCard.briefing,
        HomeCard.weather,
        HomeCard.oil,
        HomeCard.ai,
      ]);

      final p2 = HomeDashboardPrefs.fromJsonString('{"pinned":"briefing"}');
      expect(p2.visibleOrder(present: HomeCard.values.toSet()).first, HomeCard.briefing);
    });

    test('家庭动态开关与密度：关闭后家庭卡不可见；comfortable/舒适 识别', () {
      final p = HomeDashboardPrefs.fromJsonString(
        '{"show_family_on_home":false,"density":"comfortable"}',
      );
      expect(p.showFamilyOnHome, isFalse);
      expect(p.comfortable, isTrue);
      expect(p.density, 'comfortable');
      expect(p.visibleOrder(present: HomeCard.values.toSet()),
          isNot(contains(HomeCard.family)));

      final p2 = HomeDashboardPrefs.fromJsonString('{"density":"宽松"}');
      expect(p2.comfortable, isTrue);
      final p3 = HomeDashboardPrefs.fromJsonString('{"density":"compact"}');
      expect(p3.comfortable, isFalse);
    });

    test('member_settings 里的 home_json 为 Map / 字符串 / 坏值都能读', () {
      final asMap = HomeDashboardPrefs.fromMemberSettings({
        'home_json': {'hidden': ['metrics'], 'density': 'comfortable'},
      });
      expect(asMap.hidden, contains(HomeCard.metrics));
      expect(asMap.comfortable, isTrue);

      final asString = HomeDashboardPrefs.fromMemberSettings({
        'home_json': '{"order":["quick","date"]}',
      });
      expect(asString.order.take(2).toList(), [HomeCard.quick, HomeCard.date]);

      final broken = HomeDashboardPrefs.fromMemberSettings({
        'home_json': '{oops',
      });
      expect(broken.order, HomeDashboardPrefs.defaults.order);

      final none = HomeDashboardPrefs.fromMemberSettings(null);
      expect(none.order, HomeDashboardPrefs.defaults.order);
    });

    test('全部隐藏时仍有快捷动作兜底', () {
      final p = HomeDashboardPrefs.fromJsonString('{"hidden":"all"}');
      final order = p.visibleOrder(present: HomeCard.values.toSet());
      expect(order, [HomeCard.quick]);
    });
  });

  group('三指标：零值 / 有预算 / 超支', () {
    test('无预算且零消费：零值是有效状态，不显示假进度', () {
      final m = buildHomeMetrics(
        todaySpend: 0,
        pendingCount: 0,
        monthSpent: 0,
        monthBudget: 0,
        hasBudget: false,
      );
      expect(m.length, 3);
      expect(m[0].id, 'today_spend');
      expect(m[0].label, '今日支出');
      expect(m[0].value, '¥0.00');
      expect(m[0].hint, '去记一笔');
      expect(m[0].validZero, isTrue);
      expect(m[1].id, 'month_spend');
      expect(m[1].label, '本月支出');
      expect(m[1].value, '¥0.00');
      expect(m[1].hint, '未设预算 · 去设置');
      expect(m[1].tap, HomeTap.budgetSheet);
      expect(m[1].warning, isFalse);
      expect(m[2].id, 'pending');
      expect(m[2].value, '0 笔');
      expect(m[2].hint, '账目已清');
      expect(m[2].warning, isFalse);
    });

    test('有预算：显示预算余与已用百分比', () {
      final m = buildHomeMetrics(
        todaySpend: 32.5,
        pendingCount: 2,
        monthSpent: 750,
        monthBudget: 3000,
        hasBudget: true,
      );
      expect(m[0].value, '¥32.50');
      expect(m[0].hint, '已确认');
      expect(m[1].id, 'budget_left');
      expect(m[1].label, '预算余');
      expect(m[1].value, '¥2,250.00');
      expect(m[1].hint, '已用 25%');
      expect(m[1].warning, isFalse);
      expect(m[2].value, '2 笔');
      expect(m[2].warning, isTrue);
      expect(m[2].hint, '点开核对');
    });

    test('用完与超支：预算余为 ¥0 并给出红色超支提示', () {
      final usedUp = buildHomeMetrics(
        todaySpend: 0,
        pendingCount: 0,
        monthSpent: 500,
        monthBudget: 500,
        hasBudget: true,
      );
      expect(usedUp[1].value, '¥0.00');
      expect(usedUp[1].hint, '已用 100%');
      expect(usedUp[1].warning, isTrue);

      final over = buildHomeMetrics(
        todaySpend: 0,
        pendingCount: 0,
        monthSpent: 860,
        monthBudget: 500,
        hasBudget: true,
      );
      expect(over[1].value, formatHomeYuan(-360));
      expect(over[1].hint, '超支 ¥360.00');
      expect(over[1].warning, isTrue);
    });

    test('金额格式：千分位与两位小数', () {
      expect(formatHomeYuan(0), '¥0.00');
      expect(formatHomeYuan(1234.5), '¥1,234.50');
      expect(formatHomeYuan(999.999), '¥1,000.00');
    });
  });

  group('今日安排：零值 / 过多 / 排序 / 场景', () {
    test('没有任何数据：返回空列表（不足态由页面温和引导）', () {
      final rows = buildHomeSchedule(
        sceneMode: 'personal',
        coursesToday: const [],
        todos: const [],
        exams: const [],
        homework: const [],
        now: _now(),
      );
      expect(rows, isEmpty);
    });

    test('已完成待办、未来待办、已交作业不进入今日安排', () {
      final rows = buildHomeSchedule(
        sceneMode: 'personal',
        coursesToday: const [],
        todos: [
          {'id': 'a', 'title': '已完成', 'due_date': '2026-12-20', 'is_completed': true},
          {'id': 'b', 'title': '明天才做', 'due_date': '2026-12-21', 'is_completed': false},
          {'id': 'c', 'title': '状态完成', 'due_date': '2026-12-20', 'status': 'done'},
          {'id': 'd', 'title': '今天要做', 'due_date': '2026-12-20', 'is_completed': false},
        ],
        exams: const [],
        homework: [
          {'id': 'h1', 'title': '已交作业', 'due_date': '2026-12-20', 'status': 'submitted'},
          {'id': 'h2', 'title': '数学卷', 'due_date': '2026-12-20', 'subject': '数学'},
        ],
        now: _now(),
      );
      expect(rows.length, 2);
      expect(rows.map((e) => e.title), containsAll(['今天要做', '数学卷']));
      expect(rows.map((e) => e.title), isNot(contains('已完成')));
      expect(rows.map((e) => e.title), isNot(contains('明天才做')));
      expect(rows.map((e) => e.title), isNot(contains('已交作业')));
      final hw = rows.firstWhere((e) => e.kind == HomeScheduleKind.homework);
      expect(hw.timeLabel, '今天截止');
      expect(hw.meta, '作业 · 数学');
      expect(hw.tap, HomeTap.homeworkPage);
    });

    test('逾期待办最先，其次按时间；首项高亮', () {
      final rows = buildHomeSchedule(
        sceneMode: 'personal',
        coursesToday: const [],
        todos: [
          {'id': 't1', 'title': '下午开会', 'due_date': '2026-12-20', 'due_time': '15:00'},
          {'id': 't2', 'title': '上午买药', 'due_date': '2026-12-20', 'due_time': '10:30'},
          {'id': 't3', 'title': '昨天交水费', 'due_date': '2026-12-19', 'due_time': '09:00'},
        ],
        exams: const [],
        homework: const [],
        now: _now(),
      );
      expect(rows.map((e) => e.title).toList(), ['昨天交水费', '上午买药', '下午开会']);
      expect(rows[0].timeLabel, '逾期 1 天');
      expect(rows[0].urgent, isTrue);
      expect(rows[0].highlight, isTrue);
      expect(rows[1].highlight, isFalse);
      expect(rows[1].timeLabel, '10:30');
      expect(rows[2].timeLabel, '15:00');
    });

    test('数据过多：只取前 max 项（默认页面取 3）', () {
      final todos = [
        for (var i = 0; i < 9; i++)
          {
            'id': 't$i',
            'title': '待办 $i',
            'due_date': '2026-12-20',
            'due_time': '${(8 + i).toString().padLeft(2, '0')}:00',
          },
      ];
      final rows = buildHomeSchedule(
        sceneMode: 'personal',
        coursesToday: const [],
        todos: todos,
        exams: const [],
        homework: const [],
        now: _now(),
        max: 3,
      );
      expect(rows.length, 3);
      expect(rows.map((e) => e.title).toList(), ['待办 0', '待办 1', '待办 2']);
      expect(rows.first.highlight, isTrue);
    });

    test('课程按场景分人展示：仅学生场景展示今日课程，非学生场景不展示', () {
      final courses = [
        {'id': 'c1', 'name': '高等数学', 'start_period': 1, 'end_period': 2, 'location': 'A101'},
      ];
      final student = buildHomeSchedule(
        sceneMode: 'student',
        coursesToday: courses,
        todos: const [],
        exams: const [],
        homework: const [],
        now: DateTime(2026, 12, 20, 0, 5),
      );
      expect(student.any((e) => e.kind == HomeScheduleKind.course), isTrue);
      expect(student.firstWhere((e) => e.kind == HomeScheduleKind.course).title, '高等数学');
      expect(student.firstWhere((e) => e.kind == HomeScheduleKind.course).tap, HomeTap.schedulePage);

      for (final scene in ['work', 'shift', 'family', 'personal', 'elder']) {
        final rows = buildHomeSchedule(
          sceneMode: scene,
          coursesToday: courses,
          todos: const [],
          exams: const [],
          homework: const [],
          now: DateTime(2026, 12, 20, 0, 5),
        );
        expect(rows, isEmpty, reason: 'scene=$scene 不应把课程当个人安排');
      }
    });

    test('当天考试进入安排，非当天考试不进入', () {
      final rows = buildHomeSchedule(
        sceneMode: 'student',
        coursesToday: const [],
        todos: const [],
        exams: [
          {'id': 'e1', 'name': '英语四级', 'exam_date': '2026-12-20', 'start_time': '09:00', 'location': 'B201'},
          {'id': 'e2', 'name': '下周考试', 'exam_date': '2026-12-27', 'start_time': '09:00'},
        ],
        homework: const [],
        now: _now(),
      );
      expect(rows.length, 1);
      expect(rows[0].kind, HomeScheduleKind.exam);
      expect(rows[0].title, '英语四级');
      expect(rows[0].timeLabel, '09:00');
      expect(rows[0].meta, '考试 · B201');
    });

    test('dueDayLabel 相对日期文案', () {
      final now = _now();
      expect(dueDayLabel(null, now), '待安排');
      expect(dueDayLabel(DateTime(2026, 12, 18), now), '逾期 2 天');
      expect(dueDayLabel(DateTime(2026, 12, 20), now), '今天');
      expect(dueDayLabel(DateTime(2026, 12, 21), now), '明天');
      expect(dueDayLabel(DateTime(2026, 12, 22), now), '后天');
      expect(dueDayLabel(DateTime(2026, 12, 26), now), '12月26日');
    });
  });

  group('生活提醒：去重 / 零值 / 过多 / 分人 / 隐私', () {
    test('全部为空：零提醒（页面隐藏整张卡）', () {
      final r = buildHomeReminders(
        sceneMode: 'personal',
        now: _now(),
        todos: const [],
        shownScheduleKeys: const {},
        packages: const [],
        homework: const [],
        handoffs: const [],
        subscriptions: const [],
        myMemberId: 'm1',
      );
      expect(r, isEmpty);
    });

    test('已在今日安排里的待办/作业不重复进提醒', () {
      final todos = [
        {'id': 't1', 'title': '今天要做', 'due_date': '2026-12-20', 'is_completed': false},
      ];
      final schedule = buildHomeSchedule(
        sceneMode: 'personal',
        coursesToday: const [],
        todos: todos,
        exams: const [],
        homework: [
          {'id': 'h1', 'title': '数学卷', 'due_date': '2026-12-20'},
        ],
        now: _now(),
      );
      final shown = schedule.map((e) => e.dedupeKey).toSet();
      final r = buildHomeReminders(
        sceneMode: 'personal',
        now: _now(),
        todos: todos,
        shownScheduleKeys: shown,
        packages: const [],
        homework: [
          {'id': 'h1', 'title': '数学卷', 'due_date': '2026-12-20'},
        ],
        handoffs: const [],
        subscriptions: const [],
        myMemberId: 'm1',
      );
      expect(r.map((e) => e.dedupeKey), isNot(contains('todo:t1')));
      expect(r.map((e) => e.dedupeKey), isNot(contains('homework:h1')));
      expect(r, isEmpty);
    });

    test('明天到期待办进入提醒；未展示的作业也进入提醒', () {
      final r = buildHomeReminders(
        sceneMode: 'personal',
        now: _now(),
        todos: [
          {'id': 't2', 'title': '明天交材料', 'due_date': '2026-12-21', 'is_completed': false},
        ],
        shownScheduleKeys: const {},
        packages: const [],
        homework: [
          {'id': 'h2', 'title': '英语作文', 'due_date': '2026-12-22'},
        ],
        handoffs: const [],
        subscriptions: const [],
        myMemberId: 'm1',
      );
      expect(r.length, 2);
      final todo = r.firstWhere((e) => e.dedupeKey == 'todo:t2');
      expect(todo.tag, '待办');
      expect(todo.title, '明天交材料');
      expect(todo.subtitle, '明天');
      final hw = r.firstWhere((e) => e.dedupeKey == 'homework:h2');
      expect(hw.tag, '作业');
      expect(hw.subtitle, '2 天后截止');
    });

    test('取件只显示件数，不在首页泄露取件码与金额', () {
      final r = buildHomeReminders(
        sceneMode: 'personal',
        now: _now(),
        todos: const [],
        shownScheduleKeys: const {},
        packages: [
          {'id': 'p1', 'pickup_code': 'A-102', 'status': 'pending', 'station': '菜鸟'},
          {'id': 'p2', 'pickup_code': 'B-203', 'status': 'pending', 'station': '菜鸟'},
        ],
        homework: const [],
        handoffs: const [],
        subscriptions: [
          {'id': 's1', 'name': '视频会员', 'next_billing_date': '2026-12-21', 'amount': 25},
        ],
        myMemberId: 'm1',
      );
      final pkg = r.firstWhere((e) => e.tag == '取件');
      expect(pkg.title, '待取件 2 件');
      expect(pkg.id, 'packages');
      expect(pkg.subtitle.contains('A-102'), isFalse);
      expect(pkg.subtitle.contains('B-203'), isFalse);
      expect(pkg.tap, HomeTap.pickupSheet);

      final sub = r.firstWhere((e) => e.tag == '续费');
      expect(sub.title, '视频会员');
      expect(sub.subtitle, '明天自动续费 · 金额点开查看');
      expect(sub.subtitle.contains('25'), isFalse);
      expect(sub.urgent, isFalse);
      expect(sub.tap, HomeTap.assetsPage);
    });

    test('交接分人：交给别人的不提醒我，交给我的才提醒', () {
      final r = buildHomeReminders(
        sceneMode: 'family',
        now: _now(),
        todos: const [],
        shownScheduleKeys: const {},
        packages: const [],
        homework: const [],
        handoffs: [
          {'id': 'x1', 'title': '接孩子', 'status': 'pending', 'to_member_id': 'm2', 'from_name': '妈妈'},
          {'id': 'x2', 'title': '买药', 'status': 'pending', 'to_member_id': 'm1', 'from_name': '爸爸'},
          {'id': 'x3', 'title': '已完成交接', 'status': 'done', 'to_member_id': 'm1'},
          {'id': 'x4', 'title': '给所有人', 'status': 'pending', 'to_member_id': ''},
        ],
        subscriptions: const [],
        myMemberId: 'm1',
      );
      final ids = r.map((e) => e.dedupeKey).toList();
      expect(ids, contains('handoff:x2'));
      expect(ids, contains('handoff:x4'));
      expect(ids, isNot(contains('handoff:x1')));
      expect(ids, isNot(contains('handoff:x3')));
      final mine = r.firstWhere((e) => e.dedupeKey == 'handoff:x2');
      expect(mine.tag, '交接');
      expect(mine.title, '买药');
      expect(mine.subtitle, '爸爸 交来 · 待接手');
      expect(mine.tap, HomeTap.handoffsPage);
    });

    test('数据过多：提醒按优先级排序并截断到上限', () {
      final r = buildHomeReminders(
        sceneMode: 'family',
        now: _now(),
        todos: const [],
        shownScheduleKeys: const {},
        packages: [
          for (var i = 0; i < 6; i++)
            {'id': 'p$i', 'pickup_code': 'X$i', 'status': 'pending'},
        ],
        homework: const [],
        handoffs: const [],
        subscriptions: const [],
        myMemberId: 'm1',
        max: 8,
      );
      expect(r.length, 1);
      expect(r[0].title, '待取件 6 件');
    });
  });

  group('场景快捷动作', () {
    test('固定四格：记一笔 / 添待办 / 场景动作 / 全部功能', () {
      for (final scene in ['student', 'work', 'shift', 'family', 'personal', 'elder', null, 'unknown-scene', '']) {
        final acts = homeSceneQuickActions(scene);
        expect(acts.length, 4);
        expect(acts[0].kind, HomeQuickActionKind.expense);
        expect(acts[0].label, '记一笔');
        expect(acts[1].kind, HomeQuickActionKind.todo);
        expect(acts[1].label, '添待办');
        expect(acts[3].kind, HomeQuickActionKind.allFeatures);
        expect(acts[3].label, '全部功能');
      }
    });

    test('各场景的第三格', () {
      HomeQuickAction third(String? s) => homeSceneQuickActions(s)[2];
      expect(third('student').kind, HomeQuickActionKind.homework);
      expect(third('student').label, '记作业');
      expect(third('work').kind, HomeQuickActionKind.week);
      expect(third('work').label, '看本周');
      expect(third('shift').kind, HomeQuickActionKind.shift);
      expect(third('shift').label, '换班');
      expect(third('family').kind, HomeQuickActionKind.handoff);
      expect(third('family').label, '发起交接');
      expect(third('personal').kind, HomeQuickActionKind.week);
      expect(third('elder').kind, HomeQuickActionKind.week);
      expect(third(null).label, '看本周');
      // 旧别名兼容
      expect(third('standard').label, '看本周');
      expect(third('parttime').kind, HomeQuickActionKind.shift);
      expect(third('care').kind, HomeQuickActionKind.handoff);
      expect(third('study').kind, HomeQuickActionKind.homework);
    });

    test('resolveHomeScene 归一', () {
      expect(resolveHomeScene('study'), HomeScene.student);
      expect(resolveHomeScene('intern'), HomeScene.work);
      expect(resolveHomeScene('shift_worker'), HomeScene.shift);
      expect(resolveHomeScene('caregiver'), HomeScene.family);
      expect(resolveHomeScene('senior'), HomeScene.elder);
      expect(resolveHomeScene('alone'), HomeScene.personal);
      expect(resolveHomeScene(null), HomeScene.personal);
    });
  });

  group('家庭动态', () {
    test('全部为空：无动态（家庭卡隐藏）', () {
      final f = buildHomeFamilyFeed(
        now: _now(),
        messages: const [],
        handoffs: const [],
        shopping: const [],
        familyPhotos: const [],
        tripMemories: const [],
      );
      expect(f, isEmpty);
    });

    test('取最近消息、跳过本地待发送，点开进入家庭群', () {
      final f = buildHomeFamilyFeed(
        now: _now(),
        messages: [
          {'id': 'm1', 'owner_id': 'u1', 'author_name': '妈妈', 'content': '早上好', 'created_at': '2026-12-20 07:00:00'},
          {'id': 'm2', 'owner_id': 'u2', 'author_name': '姐姐', 'content': '今晚吃饺子', 'created_at': '2026-12-20 08:30:00'},
          {'id': 'm3', 'owner_id': 'u1', 'content': '本地未发出', 'created_at': '2026-12-20 08:55:00', '_local_pending': true},
        ],
        handoffs: const [],
        shopping: const [],
        familyPhotos: const [],
        tripMemories: const [],
        max: 2,
      );
      expect(f.length, 1);
      expect(f[0].kind, HomeFamilyKind.chat);
      expect(f[0].tag, '家庭');
      expect(f[0].title, '姐姐：今晚吃饺子');
      expect(f[0].subtitle, '家庭群');
      expect(f[0].tap, HomeTap.familyChat);
      expect(f[0].id, 'chat:m2');
      expect(homeRelativeTime(f[0].time, _now()), '08:30');
    });

    test('最多 max 条；消息 + 交接/购物/相册/足迹按时间混合', () {
      final f = buildHomeFamilyFeed(
        now: _now(),
        messages: [
          {'id': 'm1', 'owner_id': 'u1', 'content': '早上好', 'created_at': '2026-12-20 07:00:00'},
        ],
        handoffs: [
          {'id': 'h1', 'title': '接孩子', 'status': 'pending', 'updated_at': '2026-12-20 08:00:00'},
        ],
        shopping: [
          {'id': 's1', 'name': '牛奶', 'quantity': 2, 'status': 'pending', 'created_at': '2026-12-20 08:10:00'},
        ],
        familyPhotos: [
          {'id': 'p1', 'caption': '公园合影', 'created_at': '2026-12-20 08:20:00'},
        ],
        tripMemories: [
          {'id': 'tr1', 'title': '杭州之行', 'updated_at': '2026-12-20 08:25:00'},
        ],
        max: 2,
      );
      expect(f.length, 2);
      // 按时间倒序：今日 08:30 的聊天最新，其次 08:25 的旅行足迹；相册/购物/交接被 max=2 截断。
      expect(f.map((e) => e.kind).toList(), [HomeFamilyKind.chat, HomeFamilyKind.trip]);
      expect(f[0].tag, '家庭');
      expect(f[0].tap, HomeTap.familyChat);
      expect(f[1].tag, '足迹');
      expect(f[1].tap, HomeTap.travelPage);
      expect(f[1].title, '杭州之行');
      // 不带 created_at 的条目不会凭空排到前面。
      expect(f.where((e) => e.tag == '相册'), isEmpty);
    });

    test('家庭开关关闭 / 首页偏好：fromState 返回空家庭动态', () {
      final s = _FakeState()
        ..currentMember = {'id': 'm1', 'name': '小明'}
        ..memberSettings = {
          'home_json': {'show_family_on_home': false},
        }
        ..messages = [
          {'id': 'm1', 'owner_id': 'u1', 'content': '在吗', 'created_at': '2026-12-20 08:30:00'},
        ];
      final data = HomeDashboardData.fromState(s, now: _now());
      expect(data.prefs.showFamilyOnHome, isFalse);
      expect(data.family, isEmpty);
      expect(data.presentCards.contains(HomeCard.family), isFalse);
      expect(data.presentCards.contains(HomeCard.reminders), isFalse);
    });

    test('相对时间格式', () {
      final now = _now();
      expect(homeRelativeTime(null, now), '');
      expect(homeRelativeTime(DateTime(2026, 12, 20, 8, 5), now), '08:05');
      expect(homeRelativeTime(DateTime(2026, 12, 19, 21, 30), now), '昨天 21:30');
      expect(homeRelativeTime(DateTime(2026, 12, 15, 12, 0), now), '12月15日');
    });
  });

  group('本人数据过滤（分人）', () {
    test('homeOwnCourses：只保留当前成员名下课程，无成员不回退全部', () {
      final courses = [
        {'id': 'c1', 'name': '我的数学', 'owner_id': 'm1'},
        {'id': 'c2', 'name': '姐姐的英语', 'owner_id': 'm2'},
        {'id': 'c3', 'name': '无主课程'},
      ];
      final mine = homeOwnCourses(courses, 'm1');
      expect(mine.map((e) => e['name']).toList(), ['我的数学']);
      final other = homeOwnCourses(courses, 'm3');
      expect(other, isEmpty);
      expect(homeOwnCourses(courses, null), isEmpty);
      expect(homeOwnCourses(courses, ''), isEmpty);
    });

    test('fromState：交易/待核对/课程只算当前成员；别人的零值不影响我', () {
      final s = _FakeState()
        ..currentMember = {'id': 'm1', 'name': '小明'}
        ..sceneMode = 'student'
        ..termStartDate = '2026-09-01'
        ..transactions = [
          {'id': 't1', 'owner_id': 'm1', 'amount': 20.0, 'type': 'expense', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-20 08:00:00'},
          {'id': 't2', 'owner_id': 'm2', 'amount': 999.0, 'type': 'expense', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-20 08:10:00'},
          {'id': 't3', 'owner_id': 'm1', 'amount': 15.5, 'type': 'expense', 'confirm_status': 'pending', 'occurred_at': '2026-12-20 08:20:00'},
          {'id': 't4', 'owner_id': 'm2', 'amount': 88.0, 'type': 'expense', 'confirm_status': 'pending', 'occurred_at': '2026-12-20 08:30:00'},
          {'id': 't5', 'owner_id': 'm1', 'amount': 300.0, 'type': 'expense', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-02 10:00:00'},
          {'id': 't6', 'owner_id': 'm1', 'amount': 1000.0, 'type': 'income', 'confirm_status': 'confirmed', 'occurred_at': '2026-12-20 09:00:00'},
        ]
        ..budgets = [
          {'id': 'b1', 'month': '2026-12', 'category': '总预算', 'amount': 1000},
        ];
      final data = HomeDashboardData.fromState(s, now: _now());
      expect(data.hasBudget, isTrue);
      final today = data.metrics.firstWhere((m) => m.id == 'today_spend');
      expect(today.value, '¥20.00');
      final left = data.metrics.firstWhere((m) => m.id == 'budget_left');
      // 本月已用 = 20 + 300 = 320；余 680
      expect(left.value, '¥680.00');
      expect(left.hint, '已用 32%');
      final pending = data.metrics.firstWhere((m) => m.id == 'pending');
      expect(pending.value, '1 笔');
    });

    test('fromState：零值状态 —— 无交易无预算无内容时三指标仍在，提醒/家庭隐藏', () {
      final s = _FakeState()..currentMember = null;
      final data = HomeDashboardData.fromState(s, now: _now());
      expect(data.metrics.length, 3);
      expect(data.metrics[0].value, '¥0.00');
      expect(data.metrics[1].hint, '未设预算 · 去设置');
      expect(data.metrics[2].value, '0 笔');
      expect(data.hasBudget, isFalse);
      expect(data.schedule, isEmpty);
      expect(data.nextUp, isNull);
      expect(data.reminders, isEmpty);
      expect(data.family, isEmpty);
      expect(data.pendingOutbox, 0);
      expect(data.failedOutbox, 0);
      expect(data.quickActions.length, 4);
      expect(data.presentCards, {
        HomeCard.date,
        HomeCard.weather,
        HomeCard.metrics,
        HomeCard.oil,
        HomeCard.ai,
        HomeCard.today,
        HomeCard.quick,
        HomeCard.briefing,
      });
    });

    test('fromState：场景决定快捷动作；home_json 坏数据不影响渲染', () {
      final s = _FakeState()
        ..currentMember = {'id': 'm1'}
        ..sceneMode = 'shift'
        ..pendingOutboxCount = 2
        ..failedOutboxCount = 1
        ..memberSettings = {'home_json': '{broken'};
      final data = HomeDashboardData.fromState(s, now: _now());
      expect(data.quickActions[2].kind, HomeQuickActionKind.shift);
      expect(data.quickActions[2].label, '换班');
      expect(data.pendingOutbox, 2);
      expect(data.failedOutbox, 1);
      expect(data.prefs.order, HomeDashboardPrefs.defaults.order);
    });
  });
}
