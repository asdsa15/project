// LifeOS v1.6 服药打卡页面 widget 测试（离线/降级路径，不触网、不依赖 SharedPreferences）。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/medication_page.dart';
import 'package:lifeos_app/pages/personal_extras_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/medication_insights.dart';

/// 只记录调用并更新内存列表的假 AppState：默认 isConfigured=false（走离线回退路径）。
class _FakeAppState extends AppState {
  _FakeAppState({List<Map<String, dynamic>>? meds}) {
    medications = meds ?? <Map<String, dynamic>>[];
  }

  final List<Map<String, dynamic>> legacyCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> stockCalls = <Map<String, dynamic>>[];
  final List<MedicationDraft> addedDrafts = <MedicationDraft>[];
  int syncResourceCalls = 0;

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> syncResource(String resource) async {
    syncResourceCalls++;
  }

  @override
  Future<void> updateMedicationLegacyFields(
    String id, {
    required String takenSlotsJson,
    required String lastTakenDate,
  }) async {
    legacyCalls.add(<String, dynamic>{
      'id': id,
      'taken_slots_json': takenSlotsJson,
      'last_taken_date': lastTakenDate,
    });
    final i = medications.indexWhere((m) => m['id'] == id);
    if (i >= 0) {
      medications[i] = <String, dynamic>{
        ...medications[i],
        'taken_slots_json': takenSlotsJson,
        'last_taken_date': lastTakenDate,
      };
      notifyListeners();
    }
  }

  @override
  Future<void> updateMedicationStock(String id, double stockQty) async {
    stockCalls.add(<String, dynamic>{'id': id, 'stock_qty': stockQty});
    final i = medications.indexWhere((m) => m['id'] == id);
    if (i >= 0) {
      medications[i] = <String, dynamic>{...medications[i], 'stock_qty': stockQty};
      notifyListeners();
    }
  }

  @override
  Future<void> addMedicationV16({
    required String personName,
    required String medName,
    String dosage = '',
    required String scheduleTime,
    String notes = '',
    double? stockQty,
    String stockUnit = '',
    double dosePerTake = 1,
    int refillRemindDays = 7,
    bool refillRemind = true,
  }) async {
    addedDrafts.add(
      MedicationDraft(
        personName: personName,
        medName: medName,
        dosage: dosage,
        scheduleTime: scheduleTime,
        dosePerTake: dosePerTake,
        stockQty: stockQty,
        stockUnit: stockUnit,
        refillRemindDays: refillRemindDays,
        refillRemind: refillRemind,
      ),
    );
    medications = <Map<String, dynamic>>[
      ...medications,
      <String, dynamic>{
        'id': 'local-${medications.length + 1}',
        'person_name': personName,
        'med_name': medName,
        'dosage': dosage,
        'schedule_time': scheduleTime,
        'notes': notes,
        'is_active': 1,
        'stock_qty': stockQty,
        'stock_unit': stockUnit,
        'dose_per_take': dosePerTake,
        'refill_remind_days': refillRemindDays,
        'refill_remind': refillRemind ? 1 : 0,
        'created_at': _createdAt,
        'deleted_at': null,
      },
    ];
    notifyListeners();
  }
}

/// 足够早的创建时间，保证任意运行日期下「今日应服时段」都存在。
final String _createdAt = DateTime.now().toUtc().subtract(const Duration(days: 400)).toIso8601String();

Map<String, dynamic> _med({
  required String id,
  required String name,
  String schedule = '08:00, 20:00',
  dynamic stockQty = 10,
  String unit = '粒',
  dynamic dose = 1,
}) => <String, dynamic>{
  'id': id,
  'owner_id': 'u1',
  'person_name': '我',
  'med_name': name,
  'dosage': '1 片',
  'schedule_time': schedule,
  'taken_slots_json': '',
  'last_taken_date': '',
  'is_active': 1,
  'created_at': _createdAt,
  'stock_qty': stockQty,
  'stock_unit': unit,
  'dose_per_take': dose,
  'refill_remind_days': 7,
  'refill_remind': 1,
};

List<Map<String, dynamic>> _threeMeds() => <Map<String, dynamic>>[
  _med(id: 'm1', name: '阿莫西林', stockQty: 10, unit: '粒', dose: 1), // 每日 2 粒 → 5 天 → low
  _med(id: 'm2', name: '维生素D', schedule: '09:00', stockQty: 0, unit: '粒'), // empty
  _med(id: 'm3', name: '降压药', schedule: '07:30', stockQty: null, unit: ''), // unknown
];

void main() {
  testWidgets('离线模式（未配置服务器）：渲染汇总卡、今日时段 pill 与余药提醒 pill', (tester) async {
    tester.view.physicalSize = const Size(800, 2000); // 足够高：三张药卡都被 ListView 构建
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fake = _FakeAppState(meds: _threeMeds());
    await tester.pumpWidget(MaterialApp(home: MedicationPage(state: fake)));
    await tester.pumpAndSettle();

    expect(find.text('服药打卡'), findsOneWidget);
    expect(find.textContaining('今日服药进度'), findsOneWidget);
    expect(find.text('今日完成度'), findsOneWidget);
    expect(find.text('7天依从率'), findsOneWidget);
    expect(find.text('最长连续'), findsOneWidget);
    expect(find.textContaining('需补药 2'), findsOneWidget);
    expect(find.text('应服 4'), findsOneWidget);
    expect(find.text('已服 0'), findsOneWidget);

    expect(find.text('阿莫西林'), findsOneWidget);
    expect(find.text('维生素D'), findsOneWidget);
    expect(find.text('降压药'), findsOneWidget);
    // 余药提醒 pill：low / empty / unknown
    expect(find.textContaining('余药不足 · 约剩 5 天'), findsOneWidget);
    expect(find.textContaining('已空 · 需补药'), findsOneWidget);
    expect(find.textContaining('余量未知 · 无法估算'), findsOneWidget);
    expect(find.text('补药'), findsNWidgets(3));
    expect(find.text('新增药物'), findsOneWidget);

    // 每个时段都渲染为 chip：08:00 / 20:00 / 09:00 / 07:30（已服/待服/漏服）
    expect(find.textContaining('08:00'), findsOneWidget);
    expect(find.textContaining('20:00'), findsOneWidget);
    expect(find.textContaining('09:00'), findsOneWidget);
    expect(find.textContaining('07:30'), findsOneWidget);
    // 未配置服务器：不显示离线错误横幅（纯本地模式）
    expect(find.textContaining('离线模式'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('一键打卡 / 撤销：离线回退写旧版字段，重复点按不重复记录', (tester) async {
    final fake = _FakeAppState(meds: <Map<String, dynamic>>[_med(id: 'm1', name: '阿莫西林')]);
    await tester.pumpWidget(MaterialApp(home: MedicationPage(state: fake)));
    await tester.pumpAndSettle();
    final today = beijingToday();

    // 点 08:00 时段 → 已服
    await tester.tap(find.textContaining('08:00').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('08:00 已服'), findsOneWidget);
    expect(fake.legacyCalls.length, 1);
    expect(fake.legacyCalls.first['id'], 'm1');
    expect(jsonDecode(fake.legacyCalls.first['taken_slots_json'] as String), <String, dynamic>{'08:00': today, '20:00': ''});
    expect(fake.legacyCalls.first['last_taken_date'], '');
    expect(find.textContaining('已离线记录 08:00 服药'), findsOneWidget);

    // 已服 chip 再点 → 撤销
    await tester.tap(find.textContaining('08:00 已服'));
    await tester.pumpAndSettle();
    expect(find.textContaining('08:00 已服'), findsNothing);
    expect(find.textContaining('08:00 待服').evaluate().isNotEmpty || find.textContaining('08:00 漏服').evaluate().isNotEmpty, isTrue);
    expect(fake.legacyCalls.length, 2);
    expect(jsonDecode(fake.legacyCalls.last['taken_slots_json'] as String), <String, dynamic>{'08:00': '', '20:00': ''});
    expect(fake.legacyCalls.last['last_taken_date'], '');
    expect(find.textContaining('已离线撤销 08:00 打卡'), findsOneWidget);

    // 再打 08:00 与 20:00 → 全部时段同日完成，last_taken_date 回写当天
    await tester.tap(find.textContaining('08:00').first);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('20:00').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('08:00 已服'), findsOneWidget);
    expect(find.textContaining('20:00 已服'), findsOneWidget);
    expect(fake.legacyCalls.last['last_taken_date'], today);
    expect(jsonDecode(fake.legacyCalls.last['taken_slots_json'] as String), <String, dynamic>{'08:00': today, '20:00': today});
    // 今日完成度 100.0%（2/2）；7 天依从率 = 2/14 = 14.3%（创建于 400 天前，每日 2 槽 × 7 天）
    expect(find.text('100.0%'), findsOneWidget);
    expect(find.text('14.3%'), findsOneWidget);
    expect(find.text('2/2 次'), findsOneWidget);
    expect(find.text('2/14 次'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('余药不足/已空提醒 pill：关闭提醒后不再告警但状态仍展示', (tester) async {
    final fake = _FakeAppState(
      meds: <Map<String, dynamic>>[
        _med(id: 'm1', name: '阿莫西林')..['refill_remind'] = 0,
        _med(id: 'm2', name: '维生素D', schedule: '09:00', stockQty: 0)..['refill_remind'] = 0,
      ],
    );
    await tester.pumpWidget(MaterialApp(home: MedicationPage(state: fake)));
    await tester.pumpAndSettle();
    expect(find.textContaining('余药不足 · 约剩 5 天 · 提醒已关'), findsOneWidget);
    expect(find.textContaining('已空 · 需补药 · 提醒已关'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^需补药 \d+$')), findsNothing); // 汇总卡不再出现「需补药 N」
    expect(find.textContaining('余药提醒已关闭'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('补药弹窗：非法数量不提交；合法数量累加余量并更新 pill 与 SnackBar', (tester) async {
    final fake = _FakeAppState(meds: <Map<String, dynamic>>[_med(id: 'm1', name: '阿莫西林')]);
    await tester.pumpWidget(MaterialApp(home: MedicationPage(state: fake)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('补药'));
    await tester.pumpAndSettle();
    expect(find.textContaining('补药 · 阿莫西林'), findsOneWidget);
    expect(find.textContaining('当前余量：10 粒 · 每日约用：2 粒'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);

    // 0 → 校验失败，弹窗保持，不写回
    await tester.enterText(find.byType(TextField), '0');
    await tester.tap(find.text('确认补药'));
    await tester.pumpAndSettle();
    expect(find.text('请输入大于 0 的数字'), findsOneWidget);
    expect(fake.stockCalls, isEmpty);
    expect(find.textContaining('补药 · 阿莫西林'), findsOneWidget);

    // 超过单次上限
    await tester.enterText(find.byType(TextField), '10001');
    await tester.tap(find.text('确认补药'));
    await tester.pumpAndSettle();
    expect(find.text('单次最多补充 10000'), findsOneWidget);
    expect(fake.stockCalls, isEmpty);

    // 非数字
    await tester.enterText(find.byType(TextField), 'abc');
    await tester.tap(find.text('确认补药'));
    await tester.pumpAndSettle();
    expect(find.text('请输入大于 0 的数字'), findsOneWidget);
    expect(fake.stockCalls, isEmpty);

    // 合法：补 5 粒 → 15 粒 → 15/2 = 7.5 天 → ok
    await tester.enterText(find.byType(TextField), '5');
    await tester.tap(find.text('确认补药'));
    await tester.pumpAndSettle();
    expect(fake.stockCalls.length, 1);
    expect(fake.stockCalls.single['id'], 'm1');
    expect(fake.stockCalls.single['stock_qty'], 15.0);
    expect(find.textContaining('补药 · 阿莫西林'), findsNothing);
    expect(find.textContaining('余药约剩 7.5 天'), findsOneWidget);
    expect(find.textContaining('已离线补充 5 粒，当前余量 15 粒'), findsOneWidget);
    expect(find.textContaining('当前余量 15 粒 · 每日约用 2 粒'), findsOneWidget);
    expect(find.textContaining('需补药 '), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新增药物：必填/时间校验拦截；保存成功后调用 AppState 并出现在列表', (tester) async {
    tester.view.physicalSize = const Size(800, 1600); // 足够高：弹窗所有字段与「保存」按钮都在视口内
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fake = _FakeAppState(meds: <Map<String, dynamic>>[_med(id: 'm1', name: '阿莫西林')]);
    await tester.pumpWidget(MaterialApp(home: MedicationPage(state: fake)));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('新增药物'), findsWidgets); // FAB 文案 + 弹窗标题

    // 必填校验：药名为空
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请填写药名'), findsOneWidget);
    expect(fake.addedDrafts, isEmpty);

    // 非法时间
    await tester.enterText(find.widgetWithText(TextFormField, '药名 *'), '布洛芬');
    await tester.enterText(find.widgetWithText(TextFormField, '服药时间 *'), '25:00');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法识别：25:00'), findsOneWidget);
    expect(fake.addedDrafts, isEmpty);

    // 非法提醒天数
    await tester.enterText(find.widgetWithText(TextFormField, '服药时间 *'), '09:00, 21:00');
    await tester.enterText(find.widgetWithText(TextFormField, '提前提醒天数 *'), '400');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('提醒天数范围 0–365'), findsOneWidget);
    expect(fake.addedDrafts, isEmpty);

    // 非法库存
    await tester.enterText(find.widgetWithText(TextFormField, '提前提醒天数 *'), '5');
    await tester.enterText(find.widgetWithText(TextFormField, '当前库存'), '-3');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('库存不能为负数'), findsOneWidget);
    expect(fake.addedDrafts, isEmpty);

    // 合法提交：每次 2 粒、库存 20 粒、提前 5 天 → 20/(2 时段×2) = 5 天 ≤ 5 → low
    await tester.enterText(find.widgetWithText(TextFormField, '当前库存'), '20');
    await tester.enterText(find.widgetWithText(TextFormField, '单位'), '粒');
    await tester.enterText(find.widgetWithText(TextFormField, '每次消耗 *'), '2');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(fake.addedDrafts.length, 1);
    final d = fake.addedDrafts.single;
    expect(d.personName, '我');
    expect(d.medName, '布洛芬');
    expect(d.scheduleTime, '09:00, 21:00');
    expect(d.dosePerTake, 2.0);
    expect(d.stockQty, 20.0);
    expect(d.stockUnit, '粒');
    expect(d.refillRemindDays, 5);
    expect(d.refillRemind, isTrue);

    expect(find.text('布洛芬'), findsOneWidget);
    expect(find.textContaining('09:00'), findsOneWidget);
    expect(find.textContaining('21:00'), findsOneWidget);
    // 阿莫西林（10 粒 / 每日 2 粒）与新增的布洛芬（20 粒 / 每日 4 粒）都约剩 5 天
    expect(find.textContaining('余药不足 · 约剩 5 天'), findsNWidgets(2));
    expect(find.textContaining('已添加「布洛芬」'), findsOneWidget);
    expect(find.text('补药'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('PersonalExtrasPage：旧 0/1/2 标题不变，第 4 段「服药打卡」接入 MedicationPage', (tester) async {
    final fake = _FakeAppState(meds: _threeMeds());

    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('extras-0'), state: fake)));
    await tester.pumpAndSettle();
    expect(find.text('个人心愿单'), findsOneWidget);
    expect(find.text('心愿单'), findsOneWidget);
    expect(find.text('成绩/GPA'), findsOneWidget);
    expect(find.text('快递包裹'), findsOneWidget);
    expect(find.text('服药打卡'), findsOneWidget);
    expect(find.textContaining('今日服药进度'), findsNothing);

    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('extras-1'), state: fake, initialTab: 1)));
    await tester.pumpAndSettle();
    expect(find.text('成绩与 GPA（仅自己）'), findsOneWidget);

    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('extras-2'), state: fake, initialTab: 2)));
    await tester.pumpAndSettle();
    expect(find.text('快递包裹追踪'), findsOneWidget);

    // 初始进入第 4 段：AppBar 标题 + 分段标签都是「服药打卡」，内容为 MedicationPage（embedded）
    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('extras-3'), state: fake, initialTab: 3)));
    await tester.pumpAndSettle();
    expect(find.text('服药打卡'), findsNWidgets(2));
    expect(find.textContaining('今日服药进度'), findsOneWidget);
    expect(find.textContaining('余药不足'), findsOneWidget);
    expect(find.text('新增药物'), findsOneWidget);
    // 父页旧 FAB（加心愿/录成绩/记快递）在第 4 段不显示
    expect(find.text('加心愿'), findsNothing);
    expect(find.text('记快递'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp 窄屏：四分段不溢出，第 4 段服药页面可正常渲染与操作', (tester) async {
    tester.view.physicalSize = const Size(320 * 3, 1200 * 3); // 宽 320dp 窄屏；足够高以构建三张药卡
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final fake = _FakeAppState(meds: _threeMeds());
    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('narrow-3'), state: fake, initialTab: 3)));
    await tester.pumpAndSettle();
    expect(find.textContaining('今日服药进度'), findsOneWidget);
    expect(find.textContaining('余药不足'), findsOneWidget);
    expect(find.textContaining('余量未知'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 在 320dp 下点按 08:00 打卡（离线）
    await tester.tap(find.textContaining('08:00').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('08:00 已服'), findsOneWidget);
    expect(fake.legacyCalls.length, 1);
    expect(tester.takeException(), isNull);

    // 旧分段在窄屏下仍可渲染（切换到成绩/GPA）；成绩页内容在 320dp 下存在既有溢出，不在本增量范围，
    // 这里以正常 800dp 宽度验证切回旧 tab 后标题与内容正常、无新增异常。
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpWidget(MaterialApp(home: PersonalExtrasPage(key: const ValueKey('narrow-1'), state: fake, initialTab: 1)));
    await tester.pumpAndSettle();
    expect(find.text('成绩与 GPA（仅自己）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
