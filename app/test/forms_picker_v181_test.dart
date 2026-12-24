// v1.8.1 §2.2 全 App 表单选择器化验收：
// 1) 公共选择器组件行为（下拉搜索/自定义、成员单选/多选、中文日期/时间选择器）；
// 2) 已改造页面（作业 / 班次 / 资产-足迹）不再存在手填 YYYY-MM-DD / HH:mm 的 TextField，
//    且 360dp 宽度下表单无溢出；省市级联下拉可联动选择。

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/assets_page.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/pages/homework_page.dart';
import 'package:lifeos_app/pages/shift_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/common/app_picker_fields.dart';
import 'package:lifeos_app/widgets/common/region_cascade_fields.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _app(Widget home) => MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: home,
    );

void _setPhoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
}

void _expectNoManualDateOrTimeInputs(WidgetTester tester) {
  final pattern = RegExp(r'YYYY-MM-DD|HH:mm');
  for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
    final text =
        '${field.decoration?.labelText ?? ''} ${field.decoration?.hintText ?? ''}';
    expect(
      pattern.hasMatch(text),
      isFalse,
      reason: '仍存在手填日期/时间的输入框：$text',
    );
  }
}

class _FakeState extends AppState {
  final List<Map<String, dynamic>> saved = <Map<String, dynamic>>[];

  @override
  bool get isConfigured => true;

  @override
  Future<void> init() async {}

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> upsertLocalResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    saved.add(<String, dynamic>{
      'resource': resource,
      'row': Map<String, dynamic>.from(row),
    });
    final copy = Map<String, dynamic>.from(row);
    if (resource == 'homework') {
      final idx = homework.indexWhere((e) => e['id'] == copy['id']);
      if (idx >= 0) {
        homework[idx] = {...homework[idx], ...copy};
      } else {
        homework.insert(0, copy);
      }
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {}

  @override
  Future<void> addTransaction({
    required double amount,
    required String type,
    required String category,
    String note = '',
    String? occurredAt,
  }) async {
    saved.add(<String, dynamic>{
      'resource': 'transactions',
      'row': {'amount': amount, 'type': type, 'category': category, 'note': note},
    });
  }

  @override
  Future<void> addSubscription({
    required String name,
    required double amount,
    required String billingCycle,
    required String nextBillingDate,
  }) async {
    saved.add(<String, dynamic>{
      'resource': 'subscriptions',
      'row': {
        'name': name,
        'amount': amount,
        'billing_cycle': billingCycle,
        'next_billing_date': nextBillingDate,
      },
    });
  }

  @override
  Future<void> addCertificate({
    required String name,
    required String expiryDate,
    String certType = '证件/保单',
    int remindDaysBefore = 30,
  }) async {
    saved.add(<String, dynamic>{
      'resource': 'certificates',
      'row': {'name': name, 'cert_type': certType, 'expiry_date': expiryDate},
    });
  }

  @override
  Future<String> addTrip({
    required String cityName,
    String province = '',
    required String startDate,
    String endDate = '',
    String notes = '',
    double? lat,
    double? lng,
  }) async {
    saved.add(<String, dynamic>{
      'resource': 'trips',
      'row': {
        'city_name': cityName,
        'province': province,
        'start_date': startDate,
        'notes': notes,
      },
    });
    return 'fake-trip-id';
  }
}

_FakeState _makeState() {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final s = _FakeState();
  s.currentMember = <String, dynamic>{'id': 'm1', 'name': '小满', 'role': 'member'};
  s.familyMembers = <Map<String, dynamic>>[
    <String, dynamic>{'id': 'm1', 'name': '小满'},
    <String, dynamic>{'id': 'm2', 'name': '爸爸'},
    <String, dynamic>{'id': 'm3', 'name': '妈妈'},
  ];
  s.courses = <Map<String, dynamic>>[
    <String, dynamic>{'id': 'c-math', 'name': '高等数学', 'owner_id': 'm1'},
    <String, dynamic>{'id': 'c-eng', 'name': '大学英语', 'owner_id': 'm1'},
  ];
  return s;
}

void main() {
  group('公共选择器组件', () {
    testWidgets('AppDropdownField：搜索过滤 + 自定义兜底', (tester) async {
      var picked = '';
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: AppDropdownField<String>(
              key: const ValueKey('demo-dropdown'),
              label: '城市',
              value: picked.isEmpty ? null : picked,
              searchable: true,
              allowCustom: true,
              items: const [
                AppDropdownOption<String>(value: '北京', label: '北京'),
                AppDropdownOption<String>(value: '成都', label: '成都'),
                AppDropdownOption<String>(value: '杭州', label: '杭州'),
              ],
              onChanged: (v) => setState(() => picked = v ?? ''),
            ),
          ),
        ),
      )));

      await tester.tap(find.byKey(const ValueKey('demo-dropdown')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-search')), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '成',
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('app-dropdown-option-成都')), findsOneWidget);
      expect(find.byKey(const ValueKey('app-dropdown-option-北京')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-成都')));
      await tester.pumpAndSettle();
      expect(picked, '成都');
      expect(find.text('成都'), findsOneWidget);

      // 搜索无结果时仍可通过「自定义」兜底输入任意值。
      await tester.tap(find.byKey(const ValueKey('demo-dropdown')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '不存在',
      );
      await tester.pump();
      expect(find.text('没有匹配项'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-custom')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-custom-input')),
        '拉萨',
      );
      await tester.tap(find.byKey(const ValueKey('app-dropdown-custom-confirm')));
      await tester.pumpAndSettle();
      expect(picked, '拉萨');
      expect(find.text('拉萨'), findsOneWidget);
    });

    testWidgets('AppMemberDropdown：列出家庭成员并返回姓名', (tester) async {
      final state = _makeState();
      addTearDown(state.dispose);
      String? picked;
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: AppMemberDropdown(
              state: state,
              value: picked,
              label: '用药人',
              onChanged: (v) => setState(() => picked = v),
            ),
          ),
        ),
      )));

      await tester.tap(find.byType(AppMemberDropdown));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-小满（我）')), findsOneWidget);
      expect(find.byKey(const ValueKey('app-dropdown-option-爸爸')), findsOneWidget);
      expect(find.byKey(const ValueKey('app-dropdown-option-妈妈')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-爸爸')));
      await tester.pumpAndSettle();
      expect(picked, '爸爸');
      expect(find.text('爸爸'), findsOneWidget);
    });

    testWidgets('AppMemberMultiDropdown：成员多选并返回姓名集合', (tester) async {
      final state = _makeState();
      addTearDown(state.dispose);
      Set<String> picked = <String>{};
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: AppMemberMultiDropdown(
              state: state,
              values: picked,
              label: '同行人',
              onChanged: (v) => setState(() => picked = v),
            ),
          ),
        ),
      )));

      await tester.tap(find.byType(AppMemberMultiDropdown));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-member-multi-爸爸')), findsOneWidget);
      expect(find.byKey(const ValueKey('app-member-multi-妈妈')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-member-multi-爸爸')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-member-multi-妈妈')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-member-multi-confirm')));
      await tester.pumpAndSettle();
      expect(picked, <String>{'爸爸', '妈妈'});
      expect(find.text('妈妈、爸爸'), findsOneWidget);
    });

    testWidgets('AppDatePickerField：打开中文日期选择器并返回 YYYY-MM-DD', (tester) async {
      String? value = '2026-06-15';
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: AppDatePickerField(
              key: const ValueKey('demo-date'),
              label: '截止日期',
              value: value,
              firstDate: DateTime(2000, 1, 1),
              lastDate: DateTime(2100, 12, 31),
              onChanged: (v) => setState(() => value = v),
            ),
          ),
        ),
      )));

      await tester.tap(find.byKey(const ValueKey('demo-date')));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      expect(find.text('确定'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      await tester.tap(find.text('20'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(value, '2026-06-20');
      expect(find.text('2026-06-20'), findsOneWidget);
    });

    testWidgets('AppTimePickerField：打开时间选择器并返回 HH:mm', (tester) async {
      String? value = '09:30';
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: AppTimePickerField(
              key: const ValueKey('demo-time'),
              label: '截止时刻',
              value: value,
              clearable: false,
              onChanged: (v) => setState(() => value = v),
            ),
          ),
        ),
      )));

      await tester.tap(find.byKey(const ValueKey('demo-time')));
      await tester.pumpAndSettle();
      expect(find.text('确定'), findsOneWidget);
      // 切到键盘输入模式，输入 10:45。
      await tester.tap(find.byIcon(Icons.keyboard_outlined));
      await tester.pumpAndSettle();
      final fields = find.byType(TextField);
      expect(fields, findsNWidgets(2));
      await tester.enterText(fields.at(0), '10');
      await tester.enterText(fields.at(1), '45');
      await tester.pump();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(value, '10:45');
      expect(find.text('10:45'), findsOneWidget);
    });

    testWidgets('AppRegionCascadeField：省 → 市两级联动', (tester) async {
      String province = '';
      String city = '';
      await tester.pumpWidget(_app(Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => AppRegionCascadeField(
            provinceKey: const ValueKey('cascade-province'),
            cityKey: const ValueKey('cascade-city'),
            province: province,
            city: city,
            onChanged: (sel) => setState(() {
              province = sel?.province ?? '';
              city = sel?.city ?? '';
            }),
          ),
        ),
      )));

      await tester.tap(find.byKey(const ValueKey('cascade-province')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '四川',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-四川')));
      await tester.pumpAndSettle();
      expect(province, '四川');
      expect(city, isEmpty);

      await tester.tap(find.byKey(const ValueKey('cascade-city')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '成都',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-成都')));
      await tester.pumpAndSettle();
      expect(city, '成都');
    });
  });

  group('已改造页面（360dp）', () {
    testWidgets('HomeworkPage：课程下拉 + 日期/时间选择器，无手填格式输入框', (tester) async {
      _setPhoneSize(tester);
      final state = _makeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(_app(HomeworkPage(state: state)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('homework-fab')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.byKey(const ValueKey('homework-course-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-due-date')), findsOneWidget);
      expect(find.byKey(const ValueKey('homework-due-time')), findsOneWidget);
      expect(
        tester.widget(find.byKey(const ValueKey('homework-due-date'))),
        isA<AppDatePickerField>(),
      );
      expect(
        tester.widget(find.byKey(const ValueKey('homework-due-time'))),
        isA<AppTimePickerField>(),
      );
      _expectNoManualDateOrTimeInputs(tester);

      // 选择课程下拉与日期选择器均可正常打开。
      await tester.tap(find.byKey(const ValueKey('homework-course-field')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-高等数学')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-高等数学')));
      await tester.pumpAndSettle();
      expect(find.text('高等数学'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('homework-due-date')));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(DatePickerDialog),
          matching: find.text('取消'),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('ShiftPage：班次模板/日期/时间选择器与调班类型分段选择', (tester) async {
      _setPhoneSize(tester);
      final state = _makeState();
      addTearDown(state.dispose);
      state.shiftTemplates = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'tpl-night',
          'owner_id': 'm1',
          'name': '夜班',
          'start_time': '22:00',
          'end_time': '06:00',
          'cross_day': 1,
          'start_date': '2020-01-01',
          'cycle_days': 1,
          'color': '#6366F1',
          'notes': '',
          'is_active': 1,
        },
      ];
      await tester.pumpWidget(_app(ShiftPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const ValueKey('shift-fab')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('template-start-time')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-end-time')), findsOneWidget);
      expect(find.byKey(const ValueKey('template-start-date')), findsOneWidget);
      expect(
        tester.widget(find.byKey(const ValueKey('template-start-time'))),
        isA<AppTimePickerField>(),
      );
      expect(
        tester.widget(find.byKey(const ValueKey('template-start-date'))),
        isA<AppDatePickerField>(),
      );
      _expectNoManualDateOrTimeInputs(tester);
      await tester.tap(find.byKey(const ValueKey('template-close')));
      await tester.pumpAndSettle();

      // 打开某天详情 → 添加例外：模板下拉 + 分段类型。
      final today = DateTime.now();
      final ymd =
          '${today.year.toString().padLeft(4, '0')}-${today.month.toString().padLeft(2, '0')}-${today.day.toString().padLeft(2, '0')}';
      final dayCard = find.byKey(ValueKey('shift-day-$ymd'));
      await tester.scrollUntilVisible(
        dayCard,
        200,
        scrollable: find
            .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
            .first,
      );
      await tester.tap(dayCard);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('shift-add-exception')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('exception-template-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-date-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-kind-cancel')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-kind-override')), findsOneWidget);
      expect(find.byKey(const ValueKey('exception-kind-swap')), findsOneWidget);
      _expectNoManualDateOrTimeInputs(tester);
      await tester.tap(find.byKey(const ValueKey('exception-close')));
      await tester.pumpAndSettle();
    });

    testWidgets('AssetsPage：记账分类下拉 + 足迹省市级联选择，无手填日期输入框', (tester) async {
      _setPhoneSize(tester);
      final state = _makeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(_app(AssetsPage(state: state)));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 记账分类改为下拉（允许自定义）。
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('asset-tx-category')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('asset-tx-category')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-餐饮')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-custom')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-custom-input')),
        '宠物',
      );
      await tester.tap(find.byKey(const ValueKey('app-dropdown-custom-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('宠物'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 足迹：省份 → 城市级联 + 日期选择器。
      await tester.tap(find.text('足迹'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectNoManualDateOrTimeInputs(tester);
      expect(find.byKey(const ValueKey('asset-trip-province')), findsOneWidget);
      expect(find.byKey(const ValueKey('asset-trip-city')), findsOneWidget);
      expect(find.byKey(const ValueKey('asset-trip-date')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('asset-trip-province')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '四川',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-四川')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('asset-trip-city')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('app-dropdown-search')),
        '成都',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-成都')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final trip = state.saved.where((e) => e['resource'] == 'trips').toList();
      expect(trip, hasLength(1));
      final row = trip.single['row'] as Map<String, dynamic>;
      expect(row['city_name'], '成都');
      expect(row['province'], '四川');
      expect(row['start_date'], matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    testWidgets('FamilyHubPage：用药人/家务负责人/纪念日日期与分类均为选择器', (tester) async {
      _setPhoneSize(tester);
      final state = _makeState();
      addTearDown(state.dispose);

      // 家务：轮转成员为成员多选下拉。
      await tester.pumpWidget(_app(FamilyHubPage(key: const ValueKey('hub-chore'), state: state, initialTab: 1)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('chore-rotation-field')), findsOneWidget);
      expect(find.byType(AppMemberMultiDropdown), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 纪念日：日期选择器 + 分类下拉（可自定义）。
      await tester.pumpWidget(_app(FamilyHubPage(key: const ValueKey('hub-event'), state: state, initialTab: 2)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('event-date-field')), findsOneWidget);
      expect(find.byKey(const ValueKey('event-category-field')), findsOneWidget);
      expect(
        tester.widget(find.byKey(const ValueKey('event-date-field'))),
        isA<AppDatePickerField>(),
      );
      _expectNoManualDateOrTimeInputs(tester);
      await tester.tap(find.byKey(const ValueKey('event-category-field')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-生日')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-生日')));
      await tester.pumpAndSettle();
      expect(find.text('生日'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 用药：用药人为成员下拉，提醒时间为时间选择器。
      await tester.pumpWidget(_app(FamilyHubPage(key: const ValueKey('hub-med'), state: state, initialTab: 3)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('medication-person-field')), findsOneWidget);
      expect(find.byType(AppMemberDropdown), findsOneWidget);
      expect(find.byKey(const ValueKey('medication-time-0')), findsOneWidget);
      expect(
        tester.widget(find.byKey(const ValueKey('medication-time-0'))),
        isA<AppTimePickerField>(),
      );
      _expectNoManualDateOrTimeInputs(tester);
      await tester.tap(find.byKey(const ValueKey('medication-person-field')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('app-dropdown-option-妈妈')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-妈妈')));
      await tester.pumpAndSettle();
      expect(find.text('妈妈'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('P0-0 共享选择器空值态文字不重叠', () {
    InputDecoration _decorationOf(WidgetTester tester, Key key) {
      final decorator = tester.widget<InputDecorator>(
        find.descendant(of: find.byKey(key), matching: find.byType(InputDecorator)),
      );
      return decorator.decoration;
    }

    testWidgets('下拉 / 日期 / 时间 / 成员多选：label 始终浮动且不重复渲染 hintText', (tester) async {
      final state = _makeState();
      addTearDown(state.dispose);
      await tester.pumpWidget(_app(Scaffold(
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              AppDropdownField<String>(
                key: const ValueKey('p0-dropdown'),
                label: '快递公司',
                hint: '留空自动识别',
                value: null,
                items: const [AppDropdownOption<String>(value: '顺丰', label: '顺丰')],
                onChanged: (_) {},
              ),
              AppDatePickerField(
                key: const ValueKey('p0-date'),
                label: '出发日期',
                hint: '选择日期',
                value: null,
                onChanged: (_) {},
              ),
              AppTimePickerField(
                key: const ValueKey('p0-time'),
                label: '提醒时间',
                hint: '选择时间',
                value: null,
                onChanged: (_) {},
              ),
              AppMemberMultiDropdown(
                key: const ValueKey('p0-members'),
                state: state,
                values: const <String>{},
                label: '同行人',
                hint: '选择成员（可多选）',
                onChanged: (_) {},
              ),
            ],
          ),
        ),
      )));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      for (final key in const ['p0-dropdown', 'p0-date', 'p0-time', 'p0-members']) {
        final dec = _decorationOf(tester, ValueKey(key));
        expect(dec.floatingLabelBehavior, FloatingLabelBehavior.always, reason: '$key label 必须始终浮动');
        expect(dec.hintText, isNull, reason: '$key 不得设置重复 hintText（提示由 child 唯一渲染）');
      }
      // 空值时提示文字仍可见（由 child 渲染），且不存在「label 与提示同一行重叠」的第二份 hint 文本。
      expect(find.text('留空自动识别'), findsOneWidget);
      expect(find.text('选择日期'), findsOneWidget);
      expect(find.text('选择时间'), findsOneWidget);
      expect(find.text('选择成员（可多选）'), findsOneWidget);
    });
  });
}
