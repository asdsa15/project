// v1.7「分人展示口径一致性」验收：
// 1) 家庭页「足迹」统计行 = 足迹页「全家」口径（只算家庭可见且已发生；甲私人行程不计）；
// 2) 地图统计（主视图与全屏地图）始终跟随传入的已过滤行程列表，不再回读全量 state.trips；
// 3) myCourses 只认本人（与首页 homeOwnCourses 同一口径），无成员/无本人课程不回退家人课；
// 4) updateTrip 更新已有行程时带当前行 rev；409 rev_conflict 用服务端最新行刷新本地。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/family_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/utils/trip_scope.dart';
import 'package:lifeos_app/widgets/travel_map_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _trip(
  String id, {
  String? owner,
  String visibility = 'family',
  String city = '成都',
  String province = '四川',
  String start = '2023-08-01',
  String end = '2023-08-03',
}) =>
    {
      'id': id,
      'owner_id': ?owner,
      'visibility': visibility,
      'city_name': city,
      'province': province,
      'start_date': start,
      'end_date': end,
      'notes': '',
    };

// 假 API 客户端：只记录 upsert / 按配置抛冲突或返回列表，不发任何网络请求。
class _TripApi extends LifeOsApiClient {
  _TripApi({this.onUpsert, this.serverRows = const []})
      : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final Future<Map<String, dynamic>> Function(String resource, Map<String, dynamic> row)? onUpsert;
  final List<Map<String, dynamic>> serverRows;
  final List<(String, Map<String, dynamic>)> upserts = [];
  int listCalls = 0;

  @override
  Future<Map<String, dynamic>> upsertResource(String resource, Map<String, dynamic> row) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    if (onUpsert != null) return onUpsert!(resource, row);
    return {'ok': true, ...row};
  }

  @override
  Future<List<Map<String, dynamic>>> listResource(String resource, {int pageSize = 2000, String? cursor}) async {
    listCalls++;
    return serverRows.map(Map<String, dynamic>.from).toList();
  }
}

// 假 AppState：持有假客户端，屏蔽写后单资源同步（避免用空列表覆盖本地内存行）。
class _TripState extends AppState {
  _TripState(this._api, {List<Map<String, dynamic>> tripsInit = const [], Map<String, dynamic>? me}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = 'test-key';
    trips = tripsInit.map(Map<String, dynamic>.from).toList();
    currentMember = me;
  }

  final _TripApi _api;

  @override
  LifeOsApiClient get client => _api;

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> syncAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('家庭页足迹统计口径（familyTripStatLine）', () {
    final today = DateTime(2026, 12, 20);

    test('甲有私人行程、乙有家庭行程：只统计家庭可见的已发生行程', () {
      final trips = [
        _trip('j-private', owner: 'jia', visibility: 'self', city: '北京', province: '北京'),
        _trip('y-family', owner: 'yi', city: '成都', province: '四川'),
      ];
      // 不论当前成员是甲还是乙，家庭页都是「家庭」口径：甲私人行程不出现。
      expect(familyTripStatLine(trips, currentMemberId: 'jia', today: today), '已点亮 1 省 · 1 城');
      expect(familyTripStatLine(trips, currentMemberId: 'yi', today: today), '已点亮 1 省 · 1 城');
      expect(familyTripStatLine(trips, currentMemberId: null, today: today), '已点亮 1 省 · 1 城');
    });

    test('乙的 family 行程属于全家、甲的 self 行程不计；未来计划行程不计', () {
      final trips = [
        _trip('j-private', owner: 'jia', visibility: 'self', city: '北京', province: '北京'),
        _trip('y-family', owner: 'yi', city: '成都', province: '四川'),
        _trip('j-plan', owner: 'jia', visibility: 'family', city: '杭州', province: '浙江', start: '2027-03-01', end: '2027-03-03'),
      ];
      expect(familyTripStatLine(trips, currentMemberId: 'jia', today: today), '已点亮 1 省 · 1 城');
    });

    test('owner_id 为空的历史行视作家庭共享历史，仍计入家庭统计', () {
      final trips = [
        _trip('legacy', city: '西安', province: '陕西'),
        _trip('y-family', owner: 'yi', city: '成都', province: '四川'),
      ];
      expect(familyTripStatLine(trips, currentMemberId: 'jia', today: today), '已点亮 2 省 · 2 城');
    });

    test('与足迹页全家视图 deriveTripScope 结果一致', () {
      final trips = [
        _trip('j-private', owner: 'jia', visibility: 'self', city: '北京', province: '北京'),
        _trip('y-family', owner: 'yi', city: '成都', province: '四川'),
        _trip('legacy', city: '西安', province: '陕西'),
      ];
      // 纯函数内部走 deriveTripScope(view: all)，这里核对输出与足迹页同一路径。
      final expected = deriveTripScope(TripScopeFilter(
        trips: trips,
        currentMemberId: 'jia',
        view: kTripScopeAll,
        today: today,
      )).occurredTrips.length;
      expect(expected, 2);
      expect(familyTripStatLine(trips, currentMemberId: 'jia', today: today), '已点亮 2 省 · 2 城');
    });
  });

  group('家庭页 widget：足迹入口统计行', () {
    testWidgets('甲有私人行程、乙有家庭行程时家庭页只显示家庭口径', (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final planDate = DateTime.now().add(const Duration(days: 30)).toIso8601String().substring(0, 10);
      final state = AppState()
        ..currentMember = {'id': 'jia', 'name': '甲'}
        ..familyMembers = [
          {'id': 'jia', 'name': '甲', 'is_online': true},
          {'id': 'yi', 'name': '乙', 'is_online': false},
        ]
        ..trips = [
          _trip('j-private', owner: 'jia', visibility: 'self', city: '北京', province: '北京'),
          _trip('y-family', owner: 'yi', city: '成都', province: '四川'),
          _trip('j-plan', owner: 'jia', visibility: 'family', city: '杭州', province: '浙江', start: planDate, end: planDate),
        ];

      await tester.pumpWidget(MaterialApp(home: FamilyPage(state: state)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('家庭共享空间'), findsOneWidget);
      expect(find.text('足迹'), findsOneWidget);
      // 只有乙的家庭行程（成都）被计入：甲私人的北京、未来计划的杭州都不算。
      expect(find.text('已点亮 1 省 · 1 城'), findsOneWidget);
      expect(find.text('已点亮 2 省 · 2 城'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('TravelMapView 统计跟随传入的已过滤行程列表', () {
    setUpAll(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await rootBundle.loadString('assets/china_provinces.json');
    });

    Widget wrap(Widget child) => MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
          home: Scaffold(body: child),
        );

    Future<void> pumpMap(WidgetTester tester, TravelMapView child) async {
      await tester.pumpWidget(wrap(child));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('state.trips 含他人私人行程时，主图与全屏地图只统计传入列表', (tester) async {
      final view = TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first;
      view.physicalSize = const Size(1080, 2400);
      view.devicePixelRatio = 3.0;
      addTearDown(() {
        view.resetPhysicalSize();
        view.resetDevicePixelRatio();
      });
      // 传入的是已按「全家」过滤后的列表：仅乙的成都。
      final visible = [_trip('y-family', owner: 'yi')];
      // 全量 state 里还有甲的北京私人行程和西安历史行：地图统计不能回读它们。
      final state = AppState()
        ..currentMember = {'id': 'jia', 'name': '甲'}
        ..familyMembers = [
          {'id': 'jia', 'name': '甲'},
          {'id': 'yi', 'name': '乙'},
        ]
        ..trips = [
          _trip('j-private', owner: 'jia', visibility: 'self', city: '北京', province: '北京'),
          ...visible,
          _trip('legacy', city: '西安', province: '陕西'),
        ];

      await pumpMap(
        tester,
        TravelMapView(
          trips: visible,
          state: state,
          onTapProvince: (_) {},
          onDeleteTrip: (_) {},
          onAddTrip: () {},
        ),
      );
      expect(find.text('已点亮 1/34 省 · 1 座城市'), findsOneWidget);
      expect(find.text('北京'), findsNothing);
      expect(find.text('西安'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('全屏看地图'));
      await tester.pumpAndSettle();
      expect(find.text('已点亮 1 / 34 个省级单位 · 3%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('选择年份后打开全屏地图，统计按该年份的过滤结果而非全部行程', (tester) async {
      final view = TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first;
      view.physicalSize = const Size(1080, 2400);
      view.devicePixelRatio = 3.0;
      addTearDown(() {
        view.resetPhysicalSize();
        view.resetDevicePixelRatio();
      });
      final trips = [
        _trip('a', province: '四川', city: '成都', start: '2026-05-01', end: '2026-05-03'),
        _trip('b', province: '浙江', city: '杭州', start: '2025-10-01', end: '2025-10-03'),
      ];
      await pumpMap(
        tester,
        TravelMapView(
          trips: trips,
          onTapProvince: (_) {},
          onDeleteTrip: (_) {},
          onAddTrip: () {},
        ),
      );
      expect(find.text('已点亮 2/34 省 · 2 座城市'), findsOneWidget);

      final yearTimeline = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_YearTimeline');
      expect(yearTimeline, findsOneWidget);
      await tester.tap(find.descendant(of: yearTimeline, matching: find.text('2025年 · 1')));
      await tester.pump();
      // 主图仍显示两年的总量标题由过滤后的列表计算；时间线只剩 2025 的杭州。
      expect(find.text('杭州'), findsOneWidget);
      expect(find.text('成都'), findsNothing);
      expect(find.text('已点亮 1/34 省 · 1 座城市'), findsOneWidget);

      await tester.tap(find.byTooltip('全屏看地图'));
      await tester.pumpAndSettle();
      // 修复前这里固定用全部 trips → 2/34 · 6%；现在应是 2025 年的 1/34 · 3%。
      expect(find.text('已点亮 1 / 34 个省级单位 · 3%'), findsOneWidget);
      expect(find.text('已点亮 2 / 34 个省级单位 · 6%'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('myCourses 只返回本人课程', () {
    AppState buildState() => AppState()
      ..currentMember = {'id': 'jia', 'name': '甲'}
      ..courses = [
        {'id': 'c-jia', 'name': '高等数学', 'owner_id': 'jia', 'weekday': 1, 'start_period': 1, 'end_period': 2},
        {'id': 'c-yi', 'name': '大学英语', 'owner_id': 'yi', 'weekday': 1, 'start_period': 3, 'end_period': 4},
        {'id': 'c-legacy', 'name': '家庭旧课程', 'weekday': 2, 'start_period': 1, 'end_period': 2},
        {'id': 'c-null', 'name': '空归属课程', 'owner_id': null, 'weekday': 3, 'start_period': 1, 'end_period': 2},
      ];

    test('只包含 owner_id == 本人 的课程，家人/旧数据/空归属都不出现', () {
      final state = buildState();
      final mine = state.myCourses;
      expect(mine.map((c) => c['id']).toList(), ['c-jia']);
      expect(mine.any((c) => c['id'] == 'c-yi'), isFalse);
      expect(mine.any((c) => c['id'] == 'c-legacy'), isFalse);
      // 与首页同一口径（homeOwnCourses），不另起第三套规则。
      expect(mine.map((c) => c['id']).toList(), homeOwnCourses(state.courses, 'jia').map((c) => c['id']).toList());
      // 今日课程等派生态也不再把家人的课算进来。
      expect(state.todayCourses.every((c) => c['owner_id'] == 'jia'), isTrue);
    });

    test('本人名下没有课程时返回空列表，不回退为全家课程', () {
      final state = AppState()
        ..currentMember = {'id': 'bing', 'name': '丙'}
        ..courses = [
          {'id': 'c-jia', 'name': '高等数学', 'owner_id': 'jia'},
          {'id': 'c-yi', 'name': '大学英语', 'owner_id': 'yi'},
        ];
      expect(state.myCourses, isEmpty);
      expect(state.myCourses, homeOwnCourses(state.courses, 'bing'));
      expect(state.todayCourses, isEmpty);
      // 空态派生值安全：返回 null 而不是抛异常。
      expect(state.nowCourseToday, isNull);
      expect(state.nextCourseToday, isNull);
    });

    test('尚未识别成员时返回空列表，与首页规则一致', () {
      final state = AppState()
        ..currentMember = null
        ..courses = [
          {'id': 'c-jia', 'name': '高等数学', 'owner_id': 'jia'},
          {'id': 'c-legacy', 'name': '家庭旧课程'},
        ];
      expect(state.myCourses, isEmpty);
      expect(state.myCourses, homeOwnCourses(state.courses, null));
      expect(state.todayCourses, isEmpty);
    });

    test('addCourse 新建的课程归当前成员，立即出现在 myCourses 且不含家人课程', () async {
      final state = buildState();
      await state.addCourse(
        name: '线性代数',
        teacher: '王老师',
        location: '教一 101',
        weekday: 4,
        startPeriod: 1,
        endPeriod: 2,
      );
      final mine = state.myCourses;
      expect(mine.length, 2);
      expect(mine.any((c) => c['name'] == '线性代数' && c['owner_id'] == 'jia'), isTrue);
      expect(mine.any((c) => c['name'] == '大学英语'), isFalse);
    });
  });

  group('updateTrip 带 rev 提交与 409 刷新', () {
    test('更新已有行程时请求体带该行 rev（数字/字符串/缺省 1）', () async {
      final api = _TripApi();
      final state = _TripState(
        api,
        tripsInit: [
          {'id': 't1', 'owner_id': 'jia', 'visibility': 'family', 'city_name': '成都', 'province': '四川', 'start_date': '2026-05-01', 'end_date': '2026-05-03', 'notes': '', 'rev': 3},
        ],
        me: {'id': 'jia'},
      );
      await state.updateTrip(
        state.trips.first,
        cityName: '成都',
        province: '四川',
        startDate: '2026-05-01',
        notes: '改备注',
      );
      await state.flushOutbox();
      final tripUpserts = api.upserts.where((u) => u.$1 == 'trips').toList();
      expect(tripUpserts.length, 1);
      final payload = tripUpserts.single.$2;
      expect(payload['id'], 't1');
      expect(payload['rev'], 3);
      expect(payload['notes'], '改备注');

      // 字符串 rev 被规范化成整数。
      final api2 = _TripApi();
      final state2 = _TripState(
        api2,
        tripsInit: [
          {'id': 't2', 'owner_id': 'jia', 'city_name': '杭州', 'province': '浙江', 'start_date': '2026-05-01', 'rev': '7'},
        ],
      );
      await state2.updateTrip(state2.trips.first, cityName: '杭州', province: '浙江', startDate: '2026-05-01');
      await state2.flushOutbox();
      expect(api2.upserts.single.$2['rev'], 7);

      // 缺省 rev（旧本地行）按 1 提交，服务端已有行 rev=1 时可正常通过。
      final api3 = _TripApi();
      final state3 = _TripState(
        api3,
        tripsInit: [
          {'id': 't3', 'city_name': '西安', 'province': '陕西', 'start_date': '2026-05-01'},
        ],
      );
      await state3.updateTrip(state3.trips.first, cityName: '西安', province: '陕西', startDate: '2026-05-01');
      await state3.flushOutbox();
      expect(api3.upserts.single.$2['rev'], 1);
    });

    test('409 rev_conflict 携带最新行：用响应 row 刷新本地，不额外拉列表，行程出队', () async {
      final serverRow = {
        'id': 't1',
        'owner_id': 'yi',
        'visibility': 'family',
        'city_name': '乐山',
        'province': '四川',
        'start_date': '2026-05-01',
        'end_date': '2026-05-03',
        'notes': '乙改过的',
        'rev': 5,
      };
      final api = _TripApi(
        serverRows: [serverRow],
        onUpsert: (resource, row) async {
          throw ApiException(409, '行程已被其他成员修改', code: 'rev_conflict', row: Map<String, dynamic>.from(serverRow));
        },
      );
      final state = _TripState(
        api,
        tripsInit: [
          {'id': 't1', 'owner_id': 'jia', 'visibility': 'family', 'city_name': '成都', 'province': '四川', 'start_date': '2026-05-01', 'end_date': '2026-05-03', 'notes': '', 'rev': 3},
        ],
        me: {'id': 'jia'},
      );
      await state.updateTrip(state.trips.first, cityName: '成都', province: '四川', startDate: '2026-05-01', notes: '甲想改');
      await state.flushOutbox();

      expect(api.upserts.single.$2['rev'], 3);
      expect(api.listCalls, 0, reason: '409 响应已携带最新行，直接用 row 刷新');
      expect(state.trips.length, 1);
      expect(state.trips.single['rev'], 5);
      expect(state.trips.single['city_name'], '乐山');
      expect(state.trips.single['notes'], '乙改过的');
      expect(state.outbox.pendingCount, 0);
      expect(state.outbox.failedCount, 0);
    });

    test('409 未携带 row 时回退为按 id 拉取服务端行刷新本地', () async {
      final serverRow = {
        'id': 't1',
        'owner_id': 'jia',
        'visibility': 'family',
        'city_name': '绵阳',
        'province': '四川',
        'start_date': '2026-05-01',
        'notes': '服务端最新',
        'rev': 4,
      };
      final api = _TripApi(
        serverRows: [serverRow],
        onUpsert: (resource, row) async {
          throw ApiException(409, '版本冲突', code: 'rev_conflict');
        },
      );
      final state = _TripState(
        api,
        tripsInit: [
          {'id': 't1', 'owner_id': 'jia', 'visibility': 'family', 'city_name': '成都', 'province': '四川', 'start_date': '2026-05-01', 'notes': '', 'rev': 3},
        ],
        me: {'id': 'jia'},
      );
      await state.updateTrip(state.trips.first, cityName: '成都', province: '四川', startDate: '2026-05-01', notes: '本地改');
      await state.flushOutbox();

      expect(api.listCalls, greaterThanOrEqualTo(1));
      expect(state.trips.single['rev'], 4);
      expect(state.trips.single['city_name'], '绵阳');
      expect(state.trips.single['notes'], '服务端最新');
      expect(state.outbox.pendingCount, 0);
      expect(state.outbox.failedCount, 0);
    });
  });
}
