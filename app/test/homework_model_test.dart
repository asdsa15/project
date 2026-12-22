// 作业纯逻辑单测（LifeOS v1.7 §7.1）：
// 截止组合、紧急度分组边界、状态筛选、排序（无期限最后）、URL 校验、提交补丁。
// 纯 Dart，无网络 / 无 Flutter binding 依赖。
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/utils/homework_model.dart';

Map<String, dynamic> hw({
  String id = 'h1',
  String title = '数学作业',
  String? dueDate,
  String? dueTime,
  String status = 'pending',
  String? courseId,
  String? course,
  String? courseName,
  String? submittedAt,
  String? resourceUrl,
  String description = '',
}) =>
    <String, dynamic>{
      'id': id,
      'owner_id': 'u1',
      'title': title,
      'submit_status': status,
      'description': description,
      if (dueDate != null) 'due_date': dueDate,
      if (dueTime != null) 'due_time': dueTime,
      if (courseId != null) 'course_id': courseId,
      if (course != null) 'course': course,
      if (courseName != null) 'course_name': courseName,
      if (submittedAt != null) 'submitted_at': submittedAt,
      if (resourceUrl != null) 'resource_url': resourceUrl,
    };

void main() {
  group('combineHomeworkDue：截止时间组合', () {
    test('due_date + due_time 组合为本地时刻', () {
      final dt = combineHomeworkDue('2026-03-15', '18:30');
      expect(dt, isNotNull);
      expect(dt, DateTime(2026, 3, 15, 18, 30));
    });

    test('due_time 为空 / 空白 / 非法时按当天 23:59', () {
      for (final t in <String?>[null, '', '   ', '25:00', 'abc', '18:60']) {
        final dt = combineHomeworkDue('2026-03-15', t);
        expect(dt, DateTime(2026, 3, 15, 23, 59), reason: 'due_time=$t');
      }
    });

    test('不补零的日期与时刻也可解析（9:05 → 09:05）', () {
      expect(
        combineHomeworkDue('2026/3/5', '9:05'),
        DateTime(2026, 3, 5, 9, 5),
      );
    });

    test('无 due_date 为无期限：即使给了 due_time 也返回 null', () {
      expect(combineHomeworkDue(null, '10:00'), isNull);
      expect(combineHomeworkDue('', '10:00'), isNull);
      expect(combineHomeworkDue('   ', null), isNull);
    });

    test('非法 due_date（格式错 / 不存在的日期）为无期限', () {
      expect(combineHomeworkDue('2026-13-01', '10:00'), isNull);
      expect(combineHomeworkDue('2026-02-30', '10:00'), isNull);
      expect(combineHomeworkDue('明天', null), isNull);
    });

    test('跨月 / 跨年日期正确', () {
      expect(
        combineHomeworkDue('2026-12-31', '23:59'),
        DateTime(2026, 12, 31, 23, 59),
      );
      expect(
        combineHomeworkDue('2027-01-01', '00:00'),
        DateTime(2027, 1, 1, 0, 0),
      );
    });
  });

  group('homeworkUrgencyFor：紧急度边界', () {
    final now = DateTime(2026, 3, 10, 10, 0);

    test('现在之前（含当天更早时刻）→ 已截止', () {
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 10, 9, 59), now),
        HomeworkUrgency.overdue,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 9, 23, 59), now),
        HomeworkUrgency.overdue,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 2, 28, 0, 0), now),
        HomeworkUrgency.overdue,
      );
    });

    test('恰好等于 now 仍属今天（未过期）', () {
      expect(homeworkUrgencyFor(now, now), HomeworkUrgency.today);
    });

    test('同日稍后 / 当天 23:59 → 今天', () {
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 10, 10, 1), now),
        HomeworkUrgency.today,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 10, 23, 59), now),
        HomeworkUrgency.today,
      );
    });

    test('7天内边界：明天 00:00 到第 7 天 23:59 均为 7天内', () {
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 11, 0, 0), now),
        HomeworkUrgency.within7Days,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 17, 0, 0), now),
        HomeworkUrgency.within7Days,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 17, 23, 59), now),
        HomeworkUrgency.within7Days,
      );
    });

    test('以后边界：第 8 天 00:00 起为以后', () {
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 18, 0, 0), now),
        HomeworkUrgency.later,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 4, 30, 8, 0), now),
        HomeworkUrgency.later,
      );
    });

    test('跨月边界按自然日差计算（2/25 → 3/4 是 7天内，3/5 是以后）', () {
      final feb = DateTime(2026, 2, 25, 8, 0);
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 4, 23, 59), feb),
        HomeworkUrgency.within7Days,
      );
      expect(
        homeworkUrgencyFor(DateTime(2026, 3, 5, 0, 0), feb),
        HomeworkUrgency.later,
      );
    });

    test('无截止时间 → 无期限', () {
      expect(homeworkUrgencyFor(null, now), HomeworkUrgency.noDeadline);
    });

    test('分组标题文案与顺序', () {
      expect(
        HomeworkUrgency.values.map((u) => u.label).toList(),
        <String>['已截止', '今天', '7天内', '以后', '无期限'],
      );
    });
  });

  group('状态：中文、归一化、计数与筛选', () {
    test('normalizeHomeworkStatus 容错并回退 pending', () {
      expect(normalizeHomeworkStatus('pending'), 'pending');
      expect(normalizeHomeworkStatus('submitted'), 'submitted');
      expect(normalizeHomeworkStatus('  SUBMITTED '), 'submitted');
      expect(normalizeHomeworkStatus('graded'), 'graded');
      expect(normalizeHomeworkStatus('Graded'), 'graded');
      expect(normalizeHomeworkStatus(null), 'pending');
      expect(normalizeHomeworkStatus(''), 'pending');
      expect(normalizeHomeworkStatus('archived'), 'pending');
    });

    test('中文标签', () {
      expect(homeworkStatusLabel('pending'), '待提交');
      expect(homeworkStatusLabel('submitted'), '已提交');
      expect(homeworkStatusLabel('graded'), '已批改');
      expect(homeworkStatusLabel(null), '待提交');
      expect(homeworkStatusLabel('unknown'), '待提交');
    });

    test('筛选项为 全部/待提交/已提交/已批改', () {
      expect(
        kHomeworkStatusFilters.map((f) => f['label']).toList(),
        <String>['全部', '待提交', '已提交', '已批改'],
      );
      expect(
        kHomeworkStatusFilters.map((f) => f['value']).toList(),
        <String>['all', 'pending', 'submitted', 'graded'],
      );
    });

    test('homeworkStatusCounts 统计全部与三种状态', () {
      final items = homeworkItems(<Map<String, dynamic>>[
        hw(id: 'a', status: 'pending'),
        hw(id: 'b', status: 'pending'),
        hw(id: 'c', status: 'submitted'),
        hw(id: 'd', status: 'graded'),
        hw(id: 'e', status: 'weird'),
      ]);
      final counts = homeworkStatusCounts(items);
      expect(counts['all'], 5);
      expect(counts['pending'], 3);
      expect(counts['submitted'], 1);
      expect(counts['graded'], 1);
    });
  });

  group('HomeworkItem.fromRow：字段派生', () {
    test('完整字段与展示标签', () {
      final item = HomeworkItem.fromRow(hw(
        id: 'h9',
        title: '  第三章习题  ',
        dueDate: '2026-03-15',
        dueTime: '18:30',
        status: 'submitted',
        submittedAt: '2026-03-14T20:00:00',
        resourceUrl: 'https://example.com/hw.pdf',
        description: '第 1–10 题',
      ));
      expect(item.id, 'h9');
      expect(item.title, '第三章习题');
      expect(item.dueDate, '2026-03-15');
      expect(item.dueTime, '18:30');
      expect(item.dueAt, DateTime(2026, 3, 15, 18, 30));
      expect(item.dueTimeLabel, '18:30');
      expect(item.dueLabel, '2026-03-15 18:30');
      expect(item.status, 'submitted');
      expect(item.statusLabel, '已提交');
      expect(item.submittedAt, '2026-03-14T20:00:00');
      expect(item.resourceUrl, 'https://example.com/hw.pdf');
      expect(item.description, '第 1–10 题');
      expect(item.hasDeadline, isTrue);
      expect(item.daysUntil(DateTime(2026, 3, 10, 9)), 5);
    });

    test('只有 due_date 没有 due_time → 当天 23:59', () {
      final item = HomeworkItem.fromRow(hw(dueDate: '2026-03-15'));
      expect(item.dueTime, isNull);
      expect(item.dueAt, DateTime(2026, 3, 15, 23, 59));
      expect(item.dueTimeLabel, '23:59');
      expect(item.dueLabel, '2026-03-15 23:59');
    });

    test('无 due_date → 无期限：dueAt null、dueLabel 无期限', () {
      final item = HomeworkItem.fromRow(hw(dueTime: '10:00'));
      expect(item.hasDeadline, isFalse);
      expect(item.dueAt, isNull);
      expect(item.dueLabel, '无期限');
      expect(item.dueTimeLabel, '');
      expect(item.daysUntil(DateTime(2026, 3, 10)), isNull);
      expect(item.urgencyAt(DateTime(2026, 3, 10)), HomeworkUrgency.noDeadline);
    });

    test('课程名解析：course_id 查课程表 → course_name → 旧字段 course', () {
      final byId = HomeworkItem.fromRow(
        hw(courseId: 'c1', course: 'c1'),
        courseNames: {'c1': '高等数学'},
      );
      expect(byId.courseId, 'c1');
      expect(byId.courseName, '高等数学');

      final byExplicit = HomeworkItem.fromRow(
        hw(courseId: 'c2', courseName: '大学物理', course: 'c2'),
      );
      expect(byExplicit.courseName, '大学物理');

      final byLegacy = HomeworkItem.fromRow(hw(course: '英语'));
      expect(byLegacy.courseName, '英语');

      final none = HomeworkItem.fromRow(hw());
      expect(none.courseId, '');
      expect(none.courseName, '');
    });

    test('isOverdueAt：仅待提交且已过截止时间才提示超期', () {
      final now = DateTime(2026, 3, 10, 10, 0);
      final pendingPast =
          HomeworkItem.fromRow(hw(dueDate: '2026-03-10', dueTime: '09:00'));
      final pendingFuture =
          HomeworkItem.fromRow(hw(dueDate: '2026-03-10', dueTime: '11:00'));
      final submittedPast = HomeworkItem.fromRow(
        hw(dueDate: '2026-03-10', dueTime: '09:00', status: 'submitted'),
      );
      final gradedPast = HomeworkItem.fromRow(
        hw(dueDate: '2026-03-10', dueTime: '09:00', status: 'graded'),
      );
      final noDeadline = HomeworkItem.fromRow(hw());
      expect(pendingPast.isOverdueAt(now), isTrue);
      expect(pendingPast.urgencyAt(now), HomeworkUrgency.overdue);
      expect(pendingFuture.isOverdueAt(now), isFalse);
      expect(submittedPast.isOverdueAt(now), isFalse);
      expect(gradedPast.isOverdueAt(now), isFalse);
      expect(noDeadline.isOverdueAt(now), isFalse);
    });

    test('matchesStatusFilter：all 与空串不过滤，其余精确匹配', () {
      final pending = HomeworkItem.fromRow(hw(status: 'pending'));
      expect(pending.matchesStatusFilter('all'), isTrue);
      expect(pending.matchesStatusFilter(''), isTrue);
      expect(pending.matchesStatusFilter('pending'), isTrue);
      expect(pending.matchesStatusFilter('submitted'), isFalse);
      expect(pending.matchesStatusFilter('graded'), isFalse);
    });
  });

  group('排序与紧急度分组', () {
    final now = DateTime(2026, 3, 10, 10, 0);

    List<HomeworkItem> sample() => homeworkItems(<Map<String, dynamic>>[
          // 故意打乱输入顺序
          hw(id: 'later', title: '以后', dueDate: '2026-03-25', dueTime: '09:00'),
          hw(id: 'none_b', title: '无期限B'),
          hw(id: 'overdue2', title: '已截止2', dueDate: '2026-03-09'),
          hw(id: 'today', title: '今天', dueDate: '2026-03-10', dueTime: '23:00'),
          hw(id: 'overdue1', title: '已截止1', dueDate: '2026-03-08'),
          hw(id: 'seven', title: '第7天', dueDate: '2026-03-17', dueTime: '10:00'),
          hw(id: 'tomorrow', title: '明天', dueDate: '2026-03-11'),
          hw(id: 'none_a', title: '无期限A'),
        ]);

    test('分组顺序：已截止 / 今天 / 7天内 / 以后 / 无期限', () {
      final groups = groupHomeworkByUrgency(sample(), now: now);
      expect(
        groups.map((g) => g.label).toList(),
        <String>['已截止', '今天', '7天内', '以后', '无期限'],
      );
      expect(
        groups.map((g) => g.urgency).toList(),
        <HomeworkUrgency>[
          HomeworkUrgency.overdue,
          HomeworkUrgency.today,
          HomeworkUrgency.within7Days,
          HomeworkUrgency.later,
          HomeworkUrgency.noDeadline,
        ],
      );
    });

    test('组内与跨组排序：已截止最紧急在前，组内按截止升序，无期限最后', () {
      final groups = groupHomeworkByUrgency(sample(), now: now);
      expect(groups[0].items.map((i) => i.id).toList(), ['overdue1', 'overdue2']);
      expect(groups[1].items.map((i) => i.id).toList(), ['today']);
      expect(groups[2].items.map((i) => i.id).toList(), ['tomorrow', 'seven']);
      expect(groups[3].items.map((i) => i.id).toList(), ['later']);
      // 两个无期限按标题稳定排序
      expect(groups[4].items.map((i) => i.id).toList(), ['none_a', 'none_b']);
      for (final g in groups) {
        expect(g.count, g.items.length);
      }
      expect(groups.map((g) => g.count).reduce((a, b) => a + b), 8);
    });

    test('sortHomeworkItems：截止时间升序，无期限排最后', () {
      final sorted = sortHomeworkItems(sample());
      expect(
        sorted.map((i) => i.id).toList(),
        <String>[
          'overdue1',
          'overdue2',
          'today',
          'tomorrow',
          'seven',
          'later',
          'none_a',
          'none_b',
        ],
      );
      expect(sorted.last.dueAt, isNull);
      // 末位是 none_b，title 应为「无期限B」；倒数第二位是 none_a
      expect(sorted.last.id, 'none_b');
      expect(sorted.last.title, '无期限B');
      expect(sorted[sorted.length - 2].title, '无期限A');
    });

    test('相同截止时间按标题再按 id 稳定排序', () {
      final items = homeworkItems(<Map<String, dynamic>>[
        hw(id: 'b', title: 'Beta', dueDate: '2026-03-12'),
        hw(id: 'a', title: 'Alpha', dueDate: '2026-03-12'),
        hw(id: 'c', title: 'Alpha', dueDate: '2026-03-12'),
      ]);
      final sorted = sortHomeworkItems(items);
      expect(sorted.map((i) => i.id).toList(), ['a', 'c', 'b']);
    });

    test('空列表 → 空分组；全部无期限 → 仅无期限一组', () {
      expect(groupHomeworkByUrgency(const <HomeworkItem>[], now: now), isEmpty);
      final groups = groupHomeworkByUrgency(
        homeworkItems(<Map<String, dynamic>>[hw(id: 'x')]),
        now: now,
      );
      expect(groups.length, 1);
      expect(groups.single.urgency, HomeworkUrgency.noDeadline);
      expect(groups.single.count, 1);
    });

    test('状态筛选：待提交只含 pending；已提交 / 已批改各自独立', () {
      final items = homeworkItems(<Map<String, dynamic>>[
        hw(id: 'p1', dueDate: '2026-03-09'),
        hw(id: 's1', dueDate: '2026-03-11', status: 'submitted'),
        hw(id: 'g1', dueDate: '2026-03-12', status: 'graded'),
        hw(id: 'p2'),
      ]);

      final pending =
          groupHomeworkByUrgency(items, now: now, statusFilter: 'pending');
      expect(pending.map((g) => g.label).toList(), ['已截止', '无期限']);
      expect(
        pending.expand((g) => g.items).map((i) => i.id).toList(),
        ['p1', 'p2'],
      );

      final submitted =
          groupHomeworkByUrgency(items, now: now, statusFilter: 'submitted');
      expect(submitted.map((g) => g.label).toList(), ['7天内']);
      expect(submitted.single.items.single.id, 's1');

      final graded =
          groupHomeworkByUrgency(items, now: now, statusFilter: 'graded');
      expect(graded.single.items.single.id, 'g1');

      final all =
          groupHomeworkByUrgency(items, now: now, statusFilter: 'all');
      expect(all.expand((g) => g.items).length, 4);

      // 无匹配项的筛选 → 空分组列表（页面显示空态）
      final noMatch = groupHomeworkByUrgency(
        homeworkItems(<Map<String, dynamic>>[hw(id: 'p1', status: 'pending')]),
        now: now,
        statusFilter: 'graded',
      );
      expect(noMatch, isEmpty);
    });
  });

  group('资源链接校验', () {
    test('仅接受带主机名的 http/https 绝对地址', () {
      expect(isValidHomeworkUrl('https://example.com/hw.pdf'), isTrue);
      expect(isValidHomeworkUrl('http://example.com'), isTrue);
      expect(isValidHomeworkUrl('  https://school.edu.cn/a?b=1#c  '), isTrue);
      expect(isValidHomeworkUrl('HTTPS://EXAMPLE.COM/A'), isTrue);
    });

    test('空、无协议、非 http(s) 或非法地址均拒绝', () {
      for (final bad in <String?>[
        null,
        '',
        '   ',
        'example.com/hw',
        'www.example.com',
        'ftp://example.com/a',
        'javascript:alert(1)',
        'mailto:a@b.com',
        'https://',
        'http://',
        'https://exa mple.com',
        'http://?x=1',
      ]) {
        expect(isValidHomeworkUrl(bad), isFalse, reason: 'url=$bad');
      }
    });

    test('normalizeHomeworkUrl：空/非法 → null，合法 → trim 后原样', () {
      expect(normalizeHomeworkUrl(null), isNull);
      expect(normalizeHomeworkUrl('  '), isNull);
      expect(normalizeHomeworkUrl('ftp://x.com'), isNull);
      expect(normalizeHomeworkUrl('bad url'), isNull);
      expect(
        normalizeHomeworkUrl('  https://example.com/a  '),
        'https://example.com/a',
      );
    });
  });

  group('提交状态补丁', () {
    final now = DateTime(2026, 3, 10, 10, 30, 15);

    test('markHomeworkSubmitted：status=submitted，submitted_at=当前 ISO', () {
      final source = hw(id: 'h1', title: '数学', dueDate: '2026-03-11');
      final patch = markHomeworkSubmitted(source, now);
      expect(patch['submit_status'], 'submitted');
      expect(patch['submitted_at'], now.toIso8601String());
      // 其余字段原样保留
      expect(patch['id'], 'h1');
      expect(patch['title'], '数学');
      expect(patch['due_date'], '2026-03-11');
      // 不修改入参
      expect(source['submit_status'], 'pending');
      expect(source.containsKey('submitted_at'), isFalse);
    });

    test('undoHomeworkSubmission：回到 pending 并清空 submitted_at', () {
      final submitted = <String, dynamic>{
        ...hw(id: 'h1', status: 'submitted'),
        'submitted_at': '2026-03-10T10:30:15.000',
      };
      final patch = undoHomeworkSubmission(submitted);
      expect(patch['submit_status'], 'pending');
      expect(patch.containsKey('submitted_at'), isTrue);
      expect(patch['submitted_at'], isNull);
      expect(patch['id'], 'h1');
      // 不修改入参
      expect(submitted['submit_status'], 'submitted');
    });
  });
}
