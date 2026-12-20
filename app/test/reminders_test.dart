import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/services/reminders.dart';

void main() {
  test('Seven opt-in categories, quiet hours, completion and rotation', () {
    final now = DateTime(2026, 12, 21, 7);
    final data = <String, List<Map<String, dynamic>>>{
      'medications': [
        {'id': 'm', 'person_name': '甲', 'schedule_time': '23:10'},
      ],
      'subscriptions': [
        {'id': 's', 'next_billing_date': '2026-12-21'},
      ],
      'certificates': [
        {'id': 'c', 'expiry_date': '2026-12-22'},
      ],
      'exams': [
        {'id': 'e', 'exam_date': '2026-12-22'},
      ],
      'todos': [
        {'id': 't', 'due_date': '2026-12-22'},
        {'id': 'done', 'due_date': '2026-12-22', 'is_completed': 1},
      ],
      'packages': [
        {'id': 'p', 'status': 'pickup'},
      ],
      'chores': [
        {
          'id': 'w',
          'rotation_json': '["id:1","id:2"]',
          'week_anchor': '2026-12-21',
        },
      ],
    };
    final plan = planReminders(
      now,
      reminderLabels.keys.toSet(),
      '22:00-08:00',
      data,
      '1',
      '甲',
    );
    expect(plan.map((p) => p['title']).toSet(), reminderLabels.values.toSet());
    expect(plan.any((p) => p['key'].contains('done')), isFalse);
    expect(plan.where((p) => p['title'] == '家务轮值').length, 3);
    expect(
      plan.firstWhere((p) => p['title'] == '家庭用药')['at'],
      DateTime(2026, 12, 22, 8).millisecondsSinceEpoch,
    );
    expect(planReminders(now, {}, '22:00-08:00', data, '1', '甲'), isEmpty);
  });
}
