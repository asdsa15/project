// ignore_for_file: deprecated_member_use
// LifeOS · T13「改一处先看影响」改签复用测试。
//
// 覆盖：改签预览 → 共享三栏（本次要改 / 保留不动 / 需要核对）；
// 关闭或未确认零写入；确认时携带预览版本 expected_version；
// 409 版本冲突后清除旧预览、错误留在弹层，重新预览后按新版本再次确认。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/trip_prep/trip_prep_api.dart';
import 'package:lifeos_app/features/trip_prep/trip_reschedule_impact.dart';
import 'package:lifeos_app/features/trip_prep/trip_reschedule_sheet.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';

Map<String, dynamic> _previewJson({int version = 4}) => <String, dynamic>{
      'trip_id': 'trip_1',
      'version': version,
      'from': <String, dynamic>{
        'departure_date': '2026-12-28',
        'return_date': '2027-01-03',
      },
      'to': <String, dynamic>{
        'departure_date': '2026-12-30',
        'return_date': '2027-01-05',
      },
      'pending': <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'task_flight',
          'title': '订机票',
          'offset_days': -8,
          'from_due_date': '2026-12-20',
          'to_due_date': '2026-12-22',
          'moves': true,
        },
        <String, dynamic>{
          'id': 'task_bag',
          'title': '整理行李',
          'offset_days': -1,
          'from_due_date': '2027-01-02',
          'to_due_date': '2027-01-04',
          'moves': true,
        },
        <String, dynamic>{
          'id': 'task_visa',
          'title': '确认证件',
          'offset_days': -20,
          'from_due_date': '2026-12-08',
          'to_due_date': '2026-12-08',
          'moves': false,
        },
      ],
      'completed_unchanged': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'task_book', 'title': '订酒店', 'due_date': '2026-12-10'},
      ],
      'dropped_unchanged': <Map<String, dynamic>>[
        <String, dynamic>{'id': 'task_old', 'title': '旧攻略', 'due_date': '2026-12-01'},
      ],
      'counts': <String, dynamic>{
        'pending_total': 3,
        'pending_moving': 2,
        'pending_unchanged': 1,
        'completed_untouched': 1,
        'dropped_untouched': 1,
      },
    };

class _FakeTripPrepApi extends TripPrepApi {
  _FakeTripPrepApi(super.state);

  final List<Map<String, dynamic>> previewCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> applyCalls = <Map<String, dynamic>>[];
  int version = 4;
  bool failNextApplyWithConflict = false;

  @override
  Future<Map<String, dynamic>> reschedulePreview(
    String tripId, {
    required String departureDate,
    String? returnDate,
  }) async {
    previewCalls.add(<String, dynamic>{
      'trip_id': tripId,
      'departure_date': departureDate,
      'return_date': returnDate,
    });
    return _previewJson(version: version);
  }

  @override
  Future<Map<String, dynamic>> rescheduleApply(
    String tripId, {
    required String departureDate,
    String? returnDate,
    int? expectedVersion,
  }) async {
    applyCalls.add(<String, dynamic>{
      'trip_id': tripId,
      'departure_date': departureDate,
      'return_date': returnDate,
      'expected_version': expectedVersion,
    });
    if (failNextApplyWithConflict) {
      failNextApplyWithConflict = false;
      // 模拟别人刚更新了行程：服务端拒绝并返回最新版本号。
      version = 5;
      throw ApiException(409, '行程已被更新，请重新预览后再确认改期', code: 'version_conflict');
    }
    return <String, dynamic>{
      'ok': true,
      'applied': true,
      ..._previewJson(version: version),
    };
  }
}

Future<void> _openSheet(WidgetTester tester, TripPrepApi api, void Function(Object? result) onResult) async {
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (BuildContext context) => Scaffold(
        body: Center(
          child: ElevatedButton(
            onPressed: () async {
              final result = await showTripRescheduleSheet(
                context,
                api: api,
                tripId: 'trip_1',
                initialDeparture: '2026-12-28',
                initialReturn: '2027-01-03',
              );
              onResult(result);
            },
            child: const Text('打开改签'),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('打开改签'));
  await tester.pumpAndSettle();
  expect(find.text('改期预览 / 应用'), findsOneWidget);
}

void main() {
  group('改签影响三栏映射', () {
    test('本次要改 / 保留不动 / 需要核对 三栏覆盖服务端预览字段', () {
      final impact = buildTripRescheduleImpactPreview(_previewJson(version: 4));
      expect(impact.title, '改签前，先看影响');
      expect(impact.confirmLabel, '确认改签');
      expect(impact.cancelLabel, '先不改签');
      expect(impact.version, 4);
      expect(impact.summary, contains('2026-12-30 出发 → 2027-01-05 返程'));

      // 本次要改：日期与到期日确实变化的待办。
      expect(impact.willChange.any((l) => l.title == '出发日期：2026-12-28 → 2026-12-30'), isTrue);
      expect(impact.willChange.any((l) => l.title == '返程日期：2027-01-03 → 2027-01-05'), isTrue);
      expect(impact.willChange.any((l) => l.title == '「订机票」到期 2026-12-20 → 2026-12-22'), isTrue);
      expect(impact.willChange.any((l) => l.title == '「整理行李」到期 2027-01-02 → 2027-01-04'), isTrue);
      // 到期日没变的待办不会出现在「本次要改」。
      expect(impact.willChange.any((l) => l.title.contains('确认证件')), isFalse);

      // 保留不动：未移动待办、已完成、已丢弃、不新增、其他数据与费用。
      expect(impact.keep.any((l) => l.title == '「确认证件」到期 2026-12-08（不变）'), isTrue);
      final done = impact.keep.firstWhere((l) => l.key == 'completed');
      expect(done.title, '已完成 1 项：原到期日与完成时间都不动');
      expect(done.detail, contains('「订酒店」到期 2026-12-10'));
      final dropped = impact.keep.firstWhere((l) => l.key == 'dropped');
      expect(dropped.title, '已丢弃 1 项：保持丢弃，不恢复也不删除');
      expect(dropped.detail, contains('旧攻略'));
      expect(impact.keep.any((l) => l.title == '不新增、不重复待办'), isTrue);
      expect(impact.keep.any((l) => l.title == '其他行程数据与已记录费用不动'), isTrue);

      // 需要核对：费用/退款、日历/提醒、同行成员、版本复查。
      expect(impact.manualCheck.any((l) => l.title == '费用、账单与退款请手工核对'), isTrue);
      expect(impact.manualCheck.any((l) => l.title == '日历与外部提醒请手工核对'), isTrue);
      expect(impact.manualCheck.any((l) => l.title == '同行成员与家人请自行告知'), isTrue);
      expect(impact.manualCheck.any((l) => l.title == '确认时会复查行程版本（当前 v4）'), isTrue);
      // 不把改期说成会动票务/费用。
      expect(impact.willChange.any((l) => l.title.contains('退款') || l.title.contains('删除') || l.title.contains('费用')), isFalse);

      expect(tripRescheduleImpactCounts(impact), '本次要改 4 项 · 保留不动 5 项 · 需要核对 4 项');
    });

    test('日期不变的预览不出现在「本次要改」；结果里不含已丢弃明细也不编造', () {
      final same = _previewJson(version: 0);
      same['to'] = <String, dynamic>{'departure_date': '2026-12-28', 'return_date': '2027-01-03'};
      same['pending'] = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'task_visa',
          'title': '确认证件',
          'from_due_date': '2026-12-08',
          'to_due_date': '2026-12-08',
          'moves': false,
        },
      ];
      same['completed_unchanged'] = <Map<String, dynamic>>[];
      same['dropped_unchanged'] = <Map<String, dynamic>>[];
      final impact = buildTripRescheduleImpactPreview(same);
      expect(impact.version, isNull); // 旧服务端未返回 version 时不带版本提交（兼容）
      expect(impact.willChange.any((l) => l.key == 'departure' || l.key == 'return'), isFalse);
      expect(impact.willChange, isEmpty);
      expect(impact.manualCheck.any((l) => l.title == '确认时会复查行程版本'), isTrue);
      expect(impact.keep.any((l) => l.title == '没有已完成事项需要保留'), isTrue);
      expect(impact.keep.any((l) => l.title == '没有已丢弃事项受影响'), isTrue);

      final empty = _previewJson(version: 2);
      empty['pending'] = <Map<String, dynamic>>[];
      final none = buildTripRescheduleImpactPreview(empty);
      expect(none.willChange.any((l) => l.key == 'pending-none'), isTrue);
    });
  });

  group('改签弹层：预览只读、确认带版本、冲突后重新预览', () {
    testWidgets('预览显示共享三栏；关闭零写入；确认携带预览版本', (WidgetTester tester) async {
      final api = _FakeTripPrepApi(AppState());
      Object? result;
      var resultSet = false;
      await _openSheet(tester, api, (Object? r) {
        result = r;
        resultSet = true;
      });

      // 打开只显示表单与说明，还没有任何请求。
      expect(api.previewCalls, isEmpty);
      expect(api.applyCalls, isEmpty);
      expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsNothing);
      expect(find.textContaining('修改日期后需重新预览，确认影响后才能应用。'), findsOneWidget);

      await tester.tap(find.text('预览影响'));
      await tester.pumpAndSettle();
      expect(api.previewCalls.length, 1);
      expect(api.previewCalls.single, <String, dynamic>{
        'trip_id': 'trip_1',
        'departure_date': '2026-12-28',
        'return_date': null,
      });
      expect(api.applyCalls, isEmpty); // 预览零写入

      // 共享三栏 + 既有计数摘要同时出现。
      expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-keep')), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-manual_check')), findsOneWidget);
      expect(find.text('出发日期：2026-12-28 → 2026-12-30'), findsOneWidget);
      expect(find.text('「订机票」到期 2026-12-20 → 2026-12-22'), findsOneWidget);
      expect(find.textContaining('已完成 1 项：原到期日与完成时间都不动'), findsOneWidget);
      expect(find.textContaining('费用、账单与退款请手工核对'), findsOneWidget);
      expect(find.text('本次要改 4 项 · 保留不动 5 项 · 需要核对 4 项'), findsOneWidget);
      expect(find.textContaining('确认前只做了只读预览，不会改动行程或任何提醒'), findsOneWidget);

      // 关闭（不点应用）：弹层消失，仍然零写入，返回值 null。
      // 预览较长时标题栏可能已滚出视口，先滚回顶部再点关闭。
      await tester.ensureVisible(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('改期预览 / 应用'), findsNothing);
      expect(api.applyCalls, isEmpty);
      expect(resultSet, isTrue);
      expect(result, isNull);

      // 重新打开并确认：apply 只带预览时的 version（4），不带任何多余字段。
      await _openSheet(tester, api, (Object? r) {
        result = r;
        resultSet = true;
      });
      await tester.tap(find.text('预览影响'));
      await tester.pumpAndSettle();
      final applyButton = find.byKey(const ValueKey('trip-reschedule-apply'));
      await tester.ensureVisible(applyButton);
      await tester.pumpAndSettle();
      await tester.tap(applyButton);
      await tester.pumpAndSettle();
      expect(api.applyCalls.length, 1);
      expect(api.applyCalls.single, <String, dynamic>{
        'trip_id': 'trip_1',
        'departure_date': '2026-12-28',
        'return_date': null,
        'expected_version': 4,
      });
      expect(find.text('改期预览 / 应用'), findsNothing);
      expect(resultSet, isTrue);
      expect((result as Map)['ok'], isTrue);
      expect((result as Map)['applied'], isTrue);
    });

    testWidgets('409 版本冲突：保留错误与弹层、清除旧预览；重新预览后按新版本确认成功', (WidgetTester tester) async {
      final api = _FakeTripPrepApi(AppState())..failNextApplyWithConflict = true;
      Object? result;
      var resultSet = false;
      await _openSheet(tester, api, (Object? r) {
        result = r;
        resultSet = true;
      });

      await tester.tap(find.text('预览影响'));
      await tester.pumpAndSettle();
      expect(api.previewCalls.length, 1);
      final applyButton = find.byKey(const ValueKey('trip-reschedule-apply'));
      await tester.ensureVisible(applyButton);
      await tester.pumpAndSettle();
      await tester.tap(applyButton);
      await tester.pumpAndSettle();

      // 第一次 apply 被服务端以 409 拒绝：弹层不关闭、没有结果。
      expect(api.applyCalls.length, 1);
      expect(api.applyCalls.single['expected_version'], 4);
      expect(resultSet, isFalse);
      expect(find.text('改期预览 / 应用'), findsOneWidget);
      // 旧预览被清除，错误留在表单里，并提示需要重新预览。
      expect(find.textContaining('行程已被更新，请重新预览后再确认改期'), findsOneWidget);
      expect(find.textContaining('已清除旧预览，请重新预览后再确认。'), findsOneWidget);
      expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsNothing);
      expect(find.byKey(const ValueKey('trip-reschedule-apply')), findsNothing);
      expect(find.textContaining('修改日期后需重新预览，确认影响后才能应用。'), findsOneWidget);

      // 再次预览：拿到新版本（5）的三栏，再确认时带 5。
      await tester.tap(find.text('预览影响'));
      await tester.pumpAndSettle();
      expect(api.previewCalls.length, 2);
      expect(find.byKey(const ValueKey('change-impact-section-will_change')), findsOneWidget);
      expect(find.text('确认时会复查行程版本（当前 v5）'), findsOneWidget);
      final applyAgain = find.byKey(const ValueKey('trip-reschedule-apply'));
      await tester.ensureVisible(applyAgain);
      await tester.pumpAndSettle();
      await tester.tap(applyAgain);
      await tester.pumpAndSettle();

      expect(api.applyCalls.length, 2);
      expect(api.applyCalls.last['expected_version'], 5);
      expect(find.text('改期预览 / 应用'), findsNothing);
      expect(resultSet, isTrue);
      expect((result as Map)['ok'], isTrue);
    });
  });
}
