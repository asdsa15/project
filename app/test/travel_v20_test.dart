// 足迹 v2.0（方案 §3.5 F1–F4）自动化验收：
// 1) 纯函数：六态出行类型 / 四态交通方式缺省容错、停留天数、统计升级（国家/里程/
//    交通分布/最远/最长停留/连续出行）、年度回顾 + 去年今天、时间轴排序、省级摘要；
// 2) TravelCityMarks：visitCount / stayDays / visitTypes / transportModes / 航线分段交通方式；
// 3) 自绘足迹视图：图例 key、省份弹层「城市墙」、按交通方式航线绘制不崩；
// 4) 编辑器：出行类型 / 交通方式选择（key trip-visit-type / trip-transport-mode）落库；
// 5) TravelPage：行程卡状态胶囊、城市故事次数/停留、城记页、时间轴、长图预览、隐私说明。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/footprint.dart';
import 'package:lifeos_app/utils/travel_stats.dart';
import 'package:lifeos_app/widgets/travel_city_marks.dart';
import 'package:lifeos_app/widgets/travel_flat_map_view.dart';
import 'package:lifeos_app/widgets/trip_editor_sheet.dart';

class _SilentClient extends LifeOsApiClient {
  _SilentClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: '');
}

class _FakeAppState extends AppState {
  _FakeAppState(
    List<Map<String, dynamic>> tripsInit, {
    List<Map<String, dynamic>> memories = const [],
    List<Map<String, dynamic>> members = const [],
    Map<String, dynamic>? me,
  }) {
    trips = tripsInit;
    tripMemories = [...memories];
    familyMembers = [...members];
    currentMember = me;
  }

  final _SilentClient _client = _SilentClient();
  final List<Map<String, dynamic>> savedRows = [];

  @override
  LifeOsApiClient get client => _client;

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> upsertLocalResource(String resource, Map<String, dynamic> row) async {
    final copy = Map<String, dynamic>.from(row);
    if (resource == 'trips') {
      savedRows.add(Map<String, dynamic>.from(copy));
      final old = trips.where((t) => t['id'] == copy['id']).toList();
      final merged = <String, dynamic>{
        if (old.isNotEmpty) ...old.first,
        ...copy,
        'rev': old.isEmpty ? 1 : ((old.first['rev'] as num?)?.toInt() ?? 0) + 1,
      };
      trips = [merged, ...trips.where((t) => t['id'] != copy['id'])];
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {}
}

Map<String, dynamic> _trip(
  String id,
  String city,
  String province,
  String start,
  String end, {
  String notes = '',
  String country = '',
  String? visitType,
  String? transportMode,
  double? lat,
  double? lng,
}) =>
    {
      'id': id,
      'city_name': city,
      'province': province,
      'country': country,
      'start_date': start,
      'end_date': end,
      'notes': notes,
      'visibility': 'family',
      'photo_urls_json': '[]',
      'visit_type': ?visitType,
      'transport_mode': ?transportMode,
      'lat': ?lat,
      'lng': ?lng,
    };

List<Map<String, dynamic>> _sampleTrips() => [
      _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05',
          notes: encodeTripNotes(title: '熊猫基地', notes: '看了花花'),
          visitType: 'business',
          transportMode: 'plane'),
      _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14',
          notes: encodeTripNotes(title: '西湖', notes: ''), transportMode: 'train'),
      _trip('t3', '阿坝', '四川', '2025-10-02', '2025-10-04',
          notes: encodeTripNotes(title: '九寨沟', notes: ''), visitType: 'residence', transportMode: 'car'),
    ];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await rootBundle.loadString('assets/china_provinces.json');
  });

  setUp(() {
    final view = TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first;
    view.physicalSize = const Size(1080, 2400);
    view.devicePixelRatio = 3.0;
  });

  tearDown(() {
    final view = TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher.views.first;
    view.resetPhysicalSize();
    view.resetDevicePixelRatio();
  });

  group('v2.0 纯函数：多状态 / 停留 / 统计 / 洞察 / 时间轴', () {
    test('六态 / 四态缺省容错：旧行缺 visit_type → travel，缺 transport_mode → other', () {
      final old = _trip('o', '成都', '四川', '2026-01-01', '');
      expect(tripVisitTypeOf(old), 'travel');
      expect(tripTransportModeOf(old), 'other');
      expect(visitTypeLabel(tripVisitTypeOf(old)), '游玩');
      expect(transportModeLabel(tripTransportModeOf(old)), '其他');
      expect(normalizeTripVisitType('bad'), 'travel');
      expect(normalizeTripVisitType('BUSINESS'), 'business');
      expect(normalizeTripTransportMode('rocket'), 'other');
      expect(normalizeTripTransportMode('Plane'), 'plane');
      expect(kTripVisitTypes.length, 6);
      expect(kTripTransportModes.length, 4);
    });

    test('停留天数：含首尾、缺 end 按 1 天、end 早于 start 按 1 天、无日期为 0', () {
      expect(tripStayDays(_trip('a', '成都', '四川', '2026-05-01', '2026-05-05')), 5);
      expect(tripStayDays(_trip('b', '成都', '四川', '2026-05-01', '2026-05-01')), 1);
      expect(tripStayDays(_trip('c', '成都', '四川', '2026-05-01', '')), 1);
      expect(tripStayDays(_trip('d', '成都', '四川', '2026-05-05', '2026-05-01')), 1);
      expect(tripStayDays(_trip('e', '成都', '四川', '', '')), 0);
    });

    test('统计升级：省/城/国家、停留、交通分布、最远、最长停留城市、连续出行', () {
      final trips = [
        ..._sampleTrips(),
        _trip('jp', '东京', '日本', '2026-07-01', '2026-07-05',
            country: '日本', visitType: 'travel', transportMode: 'plane', lat: 35.6762, lng: 139.6503),
        _trip('cd2', '成都', '四川', '2024-02-01', '2024-02-02', transportMode: 'car'),
      ];
      const known = ['四川', '浙江', '北京', '上海'];
      final stats = computeTravelStats(trips, knownProvinceShortNames: known);
      expect(stats.tripCount, 5);
      expect(stats.provinceCount, 2, reason: '四川 / 浙江；海外不计省级进度');
      expect(stats.cityCount, 3, reason: '成都 / 杭州 / 阿坝（与 summarizeTrips 口径一致）');
      expect(stats.countryCount, 1, reason: '日本');
      expect(stats.totalStayDays, 5 + 3 + 3 + 5 + 2);
      expect(stats.transportCount('plane'), 2);
      expect(stats.transportCount('train'), 1);
      expect(stats.transportCount('car'), 2);
      expect(stats.transportCount('other'), 0);
      expect(stats.transportPercent('plane'), closeTo(40, 1e-6));
      expect(stats.visitTypeCount('business'), 1);
      expect(stats.longestStayCity, '成都');
      expect(stats.longestStayDays, 7, reason: '2026 年 5 天 + 2024 年 2 天');
      expect(stats.longestStreakDays, 5);
      expect(stats.years, [2026, 2025, 2024]);
      // 最远一段 = 成都 → 东京（2026 年按出发日期排序：杭州 → 成都 → 东京）。
      expect(stats.farthestLeg.fromCity, '成都');
      expect(stats.farthestLeg.toCity, '东京');
      expect(stats.farthestLeg.km, closeTo(haversineKm(30.5728, 104.0668, 35.6762, 139.6503), 1));
      expect(stats.totalMileageKm, greaterThan(stats.farthestLeg.km));
    });

    test('年度回顾 + 去年今天：今年省城/最远/最久停留，往年同日行程与回忆', () {
      final trips = [
        ..._sampleTrips(),
        _trip('jp', '东京', '日本', '2026-07-01', '2026-07-05',
            country: '日本', visitType: 'travel', transportMode: 'plane', lat: 35.6762, lng: 139.6503),
      ];
      final memories = [
        {'id': 'm1', 'trip_id': 't1', 'content': '第一次看熊猫', 'created_at': '2024-10-02T10:00:00'},
        {'id': 'm2', 'trip_id': 't1', 'content': '已删除', 'created_at': '2024-10-02T10:00:00', 'deleted_at': '2024-10-03T10:00:00'},
      ];
      const known = ['四川', '浙江', '北京', '上海'];
      final insights = buildTravelInsights(trips, DateTime(2026, 10, 2),
          knownProvinceShortNames: known, memories: memories);
      expect(insights.year, 2026);
      expect(insights.yearTripCount, 3);
      expect(insights.yearProvinceCount, 2);
      expect(insights.yearCityCount, 2);
      expect(insights.yearStayDays, 5 + 3 + 5);
      expect(insights.yearFarthest.toCity, '东京');
      expect(insights.yearLongestStayCity, '成都');
      expect(insights.yearLongestStayDays, 5);
      // 去年今天：2025-10-02 阿坝行程 + 2024-10-02 回忆（软删的忽略）。
      expect(insights.onThisDay.length, 2);
      expect(insights.onThisDay.first.kind, 'trip');
      expect(insights.onThisDay.first.yearsAgo, 1);
      expect(insights.onThisDay.first.city, '阿坝');
      expect(insights.onThisDay.last.kind, 'memory');
      expect(insights.onThisDay.last.yearsAgo, 2);
      expect(insights.onThisDay.last.title, '第一次看熊猫');
      expect(insights.overall.tripCount, 4);

      // 没有同日记录时 onThisDay 为空；今年没有行程时 hasYearTrips=false。
      final empty = buildTravelInsights(trips, DateTime(2030, 1, 1), knownProvinceShortNames: known);
      expect(empty.onThisDay, isEmpty);
      expect(empty.hasYearTrips, isFalse);
    });

    test('时间轴：按日期倒序合并行程与回忆，软删回忆忽略，同日行程在前', () {
      final trips = _sampleTrips();
      final memories = [
        {'id': 'm1', 'trip_id': 't1', 'content': '火锅真香', 'created_at': '2026-05-01T10:00:00'},
        {'id': 'm2', 'trip_id': 't1', 'content': '删掉的', 'created_at': '2026-06-01T10:00:00', 'deleted_at': '2026-06-02T10:00:00'},
      ];
      final items = buildTravelTimeline(trips, memories);
      expect(items.length, 4);
      // 2026-05-01：行程 t1 在回忆 m1 之前（同日）。
      expect(items[0].kind, 'trip');
      expect(items[0].trip?['id'], 't1');
      expect(items[1].kind, 'memory');
      expect(items[1].memory?['content'], '火锅真香');
      expect(items[2].trip?['id'], 't2');
      expect(items[3].trip?['id'], 't3');
      expect(items.any((e) => e.memory?['id'] == 'm2'), isFalse);
    });

    test('省级到访摘要：次数 / 停留 / 主导出行类型', () {
      final summaries = buildProvinceVisitSummaries(_sampleTrips(), knownProvinceShortNames: const ['四川', '浙江']);
      expect(summaries['四川']!.visitCount, 2);
      expect(summaries['四川']!.stayDays, 8, reason: '成都 5 天 + 阿坝 3 天');
      expect(summaries['四川']!.dominantType, 'residence', reason: '四川：居住 1 vs 出差 1 并列按六态顺序取先者');
      expect(summaries['浙江']!.visitCount, 1);
      expect(summaries['浙江']!.dominantType, 'travel');
    });
  });

  group('v2.0 TravelCityMarks 扩展', () {
    test('城市累计次数 / 停留天数 / 类型 / 交通方式；航线分段记录交通方式', () {
      final trips = [
        ..._sampleTrips(),
        _trip('t4', '成都', '四川', '2026-06-01', '2026-06-03', transportMode: 'train'),
        _trip('t5', '杭州', '浙江', '2026-01-05', '2026-01-06', transportMode: 'plane'),
      ];
      final marks = buildTravelCityMarks(trips: trips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      final cd = marks.all.firstWhere((c) => c.name == '成都');
      expect(cd.visitCount, 2);
      expect(cd.stayDays, 8);
      expect(cd.visitTypes, containsAll(['business', 'travel']));
      expect(cd.transportModes, containsAll(['plane', 'train']));
      expect(cd.latestDate?.year, 2026);
      final hz = marks.all.firstWhere((c) => c.name == '杭州');
      expect(hz.visitCount, 2);
      expect(hz.stayDays, 5);
      // 2026 年：杭州(01-05) → 杭州(03-12 同城合并) → 成都(05-01) → 成都(06-01 同城合并)。
      final route2026 = marks.routes.firstWhere((r) => r.year == 2026);
      expect(route2026.cityKeys, ['浙江|杭州', '四川|成都']);
      expect(route2026.segmentModes.length, 1);
      expect(route2026.segmentModes.single, 'plane');
      expect(route2026.modeForSegment(0), 'plane');
      // 旧行缺 transport_mode → other。
      final oldMarks = buildTravelCityMarks(
        trips: [
          _trip('a', '杭州', '浙江', '2026-01-01', '2026-01-02'),
          _trip('b', '成都', '四川', '2026-02-01', '2026-02-02'),
        ],
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
      );
      expect(oldMarks.routes.single.segmentModes, ['other']);
      expect(oldMarks.pins.first.visitTypes, ['travel']);
    });
  });

  group('v2.0 自绘足迹视图：图例 / 城市墙 / 按交通方式航线', () {
    Widget wrap(Widget child) => MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
          home: Scaffold(body: child),
        );

    Future<void> settleGeo(WidgetTester tester) async {
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
    }

    testWidgets('图例 key 存在、航线按 plane/train/car/other 绘制不崩；省份弹层城市墙按次数排序', (tester) async {
      final trips = [
        _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05', transportMode: 'plane'),
        _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14', transportMode: 'train'),
        _trip('t3', '成都', '四川', '2026-06-01', '2026-06-03', transportMode: 'car'),
        _trip('t4', '广州', '广东', '2026-07-01', '2026-07-02', transportMode: 'other'),
      ];
      final marks = buildTravelCityMarks(trips: trips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      await tester.pumpWidget(wrap(TravelFlatMapView(
        trips: trips,
        marks: marks,
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
        disableAnimations: true,
      )));
      await settleGeo(tester);
      expect(tester.takeException(), isNull);
      // 新平面层图例为静态小胶囊（已点亮 / 未点亮 / 城市），不再展开占地。
      expect(find.byKey(const ValueKey('travel-footprint-legend')), findsOneWidget);
      expect(find.text('已点亮'), findsOneWidget);
      expect(find.text('未点亮'), findsOneWidget);
      expect(find.text('城市'), findsOneWidget);

      // 点已点亮省份 → 省份弹层「城市墙」按到访次数排序（成都 2 次在前）。
      // 省份命中区与城市光点可能重叠，点命中区左上角（避开城市光点手势区）。
      final provTarget = find.byKey(const ValueKey('travel-footprint-province-四川'));
      final rect = tester.getRect(provTarget);
      await tester.tapAt(rect.topLeft + const Offset(2, 2));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-footprint-province-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-province-city-wall')), findsOneWidget);
      final cdChip = find.byKey(const ValueKey('travel-footprint-sheet-city-四川|成都'));
      expect(cdChip, findsOneWidget);
      expect(find.textContaining('成都 · 2次'), findsOneWidget);
      expect(find.textContaining('去过的年份：2026'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('v2.0 编辑器：出行类型 / 交通方式', () {
    testWidgets('选择出差 + 火车后保存，row 写入 visit_type / transport_mode；旧行缺省回填游玩/其他', (tester) async {
      final state = _FakeAppState(const []);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: TextButton(
                key: const ValueKey('open-editor'),
                onPressed: () => Navigator.of(ctx).push(MaterialPageRoute<void>(
                  builder: (_) => TravelEditorPage(state: state),
                )),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-editor')));
      await tester.pumpAndSettle();
      expect(find.byType(TravelEditorPage), findsOneWidget);

      // 默认选中游玩 / 其他。
      final defaultVisit = find.byKey(const ValueKey('trip-visit-type-travel'));
      final defaultMode = find.byKey(const ValueKey('trip-transport-mode-other'));
      await tester.ensureVisible(defaultVisit);
      await tester.pump();
      expect(tester.widget<ChoiceChip>(defaultVisit).selected, isTrue);
      expect(find.byKey(const ValueKey('trip-visit-type')), findsOneWidget);
      expect(find.byKey(const ValueKey('trip-transport-mode')), findsOneWidget);

      // 改选出差 / 火车。
      final business = find.byKey(const ValueKey('trip-visit-type-business'));
      await tester.ensureVisible(business);
      await tester.pump();
      await tester.tap(business);
      await tester.pump();
      final train = find.byKey(const ValueKey('trip-transport-mode-train'));
      await tester.ensureVisible(train);
      await tester.pump();
      await tester.tap(train);
      await tester.pump();
      expect(tester.widget<ChoiceChip>(defaultMode).selected, isFalse);

      // 选城市 + 保存。
      final search = find.byKey(const ValueKey('travel-editor-search'));
      await tester.ensureVisible(search);
      await tester.pump();
      await tester.enterText(search, '成都');
      await tester.pump();
      final result0 = find.byKey(const ValueKey('travel-editor-result-0'));
      await tester.ensureVisible(result0);
      await tester.pump();
      await tester.tap(result0);
      await tester.pump();
      final save = find.byKey(const ValueKey('travel-editor-save'));
      await tester.ensureVisible(save);
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();

      expect(state.savedRows.length, 1);
      final row = state.savedRows.single;
      expect(row['visit_type'], 'business');
      expect(row['transport_mode'], 'train');
      expect(row['city_name'], '成都');
      expect(tester.takeException(), isNull);
      // 清掉保存成功的 SnackBar 计时器，避免残留 Timer。
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // 编辑旧行（缺 visit_type / transport_mode）：默认回填游玩 / 其他，仍写入两字段。
      final oldRow = _trip('old', '杭州', '浙江', '2026-01-01', '2026-01-02');
      final editState = _FakeAppState([oldRow]);
      addTearDown(editState.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: TextButton(
                key: const ValueKey('open-edit-editor'),
                onPressed: () => Navigator.of(ctx).push(MaterialPageRoute<void>(
                  builder: (_) => TravelEditorPage(state: editState, existing: oldRow),
                )),
                child: const Text('open edit'),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-edit-editor')));
      await tester.pumpAndSettle();
      final editVisit = find.byKey(const ValueKey('trip-visit-type-travel'));
      await tester.ensureVisible(editVisit);
      await tester.pump();
      expect(tester.widget<ChoiceChip>(editVisit).selected, isTrue);
      final editSave = find.byKey(const ValueKey('travel-editor-save'));
      await tester.ensureVisible(editSave);
      await tester.pump();
      await tester.tap(editSave);
      await tester.pumpAndSettle();
      expect(editState.savedRows.single['visit_type'], 'travel');
      expect(editState.savedRows.single['transport_mode'], 'other');
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    });
  });

  group('v2.0 TravelPage：胶囊 / 城记 / 时间轴 / 长图 / 隐私', () {
    Widget wrap(AppState state) => MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
          home: TravelPage(state: state, disableMapAnimations: true, initialSphereMode: false),
        );

    Future<void> pumpPage(WidgetTester tester, AppState state) async {
      await tester.pumpWidget(wrap(state));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 140));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 400));
      // 抽屉展开到全展开（16 → 45 → 88）。
      final handle = find.byKey(const ValueKey('travel-sheet-handle'));
      for (var i = 0; i < 2; i++) {
        await tester.tap(handle);
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 60));
    }

    testWidgets('360dp 不溢出；行程卡状态胶囊 / 洞察卡 / 快捷入口齐全', (tester) async {
      tester.view.physicalSize = const Size(1080, 7200);
      final state = _FakeAppState(_sampleTrips(), memories: [
        {'id': 'm1', 'trip_id': 't1', 'content': '火锅真香', 'created_at': '2026-05-02T10:00:00'},
      ]);
      addTearDown(state.dispose);
      await pumpPage(tester, state);
      expect(tester.takeException(), isNull);

      // 行程卡状态胶囊（出行类型 + 交通方式）。
      expect(find.byKey(const ValueKey('travel-trip-visit-t1')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-trip-transport-t1')), findsOneWidget);
      expect(find.text('出差'), findsWidgets);
      expect(find.text('游玩'), findsWidgets);
      // 洞察卡（年度回顾 + 统计升级）。
      expect(find.byKey(const ValueKey('travel-insights-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-insights-year-line')), findsOneWidget);
      final statsLine = tester.widget<Text>(find.byKey(const ValueKey('travel-stats-insights'))).data!;
      expect(statsLine, contains('国'));
      expect(statsLine, contains('停留'));
      expect(statsLine, contains('最长连续出行'));
      expect(statsLine, contains('飞机1/火车1/自驾1/其他0'));
      // 快捷入口（新增相册回填后横向滚动条末尾包含隐私按钮）。
      expect(find.byKey(const ValueKey('travel-city-diary-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-timeline-toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-share-long-image')), findsOneWidget);
      await tester.drag(find.byKey(const ValueKey('travel-share-long-image')), const Offset(-260, 0));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-privacy-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-legend')), findsOneWidget);
    });

    testWidgets('城市故事显示次数/停留；城记卡片墙/票根册/城市故事；时间轴切换；长图预览；隐私说明', (tester) async {
      tester.view.physicalSize = const Size(1080, 7200);
      final state = _FakeAppState(_sampleTrips(), memories: [
        {'id': 'm1', 'trip_id': 't1', 'content': '火锅真香', 'created_at': '2026-05-02T10:00:00'},
      ]);
      addTearDown(state.dispose);
      await pumpPage(tester, state);
      expect(tester.takeException(), isNull);

      // 1) 城市故事：去过 N 次 · 累计停留 X 天。
      await tester.tap(find.byKey(const ValueKey('travel-city-chip-浙江|杭州')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-city-story')), findsOneWidget);
      final visitLine = tester.widget<Text>(find.byKey(const ValueKey('travel-city-visit-summary'))).data!;
      expect(visitLine, contains('去过 1 次'));
      expect(visitLine, contains('累计停留 3 天'));
      await tester.tap(find.byKey(const ValueKey('travel-city-story-back')));
      await tester.pumpAndSettle();

      // 2) 城记：入口 → 卡片墙（最近排序）→ 次数排序 → 票根册 → 城市故事。
      final diaryBtn = find.byKey(const ValueKey('travel-city-diary-btn'));
      await tester.ensureVisible(diaryBtn);
      await tester.pumpAndSettle();
      await tester.tap(diaryBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-city-diary')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-city-diary-card-四川|成都')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-city-diary-card-浙江|杭州')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('travel-city-diary-sort-count')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('travel-city-diary-style-ticket')));
      await tester.pump();
      expect(find.byKey(const ValueKey('travel-city-diary-ticket-mode')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-city-diary-ticket-四川|成都')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('travel-city-diary-style-wall')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('travel-city-diary-card-浙江|杭州')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-city-diary-story')), findsOneWidget);
      final diarySummary = tester.widget<Text>(find.byKey(const ValueKey('travel-city-diary-story-summary'))).data!;
      expect(diarySummary, contains('去过 1 次'));
      expect(diarySummary, contains('累计停留 3 天'));
      await tester.tap(find.byKey(const ValueKey('travel-city-diary-story-back')));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-city-diary')), findsNothing);

      // 3) 时间轴视图：切换后按日期展示行程 + 回忆。
      final toggle = find.byKey(const ValueKey('travel-timeline-toggle'));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-timeline-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-timeline-memory-m1')), findsOneWidget);
      expect(find.text('火锅真香'), findsOneWidget);
      // 切回年份视图。
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-timeline-view')), findsNothing);
      expect(find.text('2026 年'), findsOneWidget);

      // 4) 生成足迹长图：预览弹窗（离线卡片 + 保存按钮）。
      final shareBtn = find.byKey(const ValueKey('travel-share-long-image'));
      await tester.ensureVisible(shareBtn);
      await tester.pumpAndSettle();
      await tester.tap(shareBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-share-preview')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-share-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-share-mini-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-share-save')), findsOneWidget);
      expect(find.text('保存长图'), findsOneWidget);
      expect(find.textContaining('足迹示意'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('travel-share-close')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-share-preview')), findsNothing);

      // 5) 隐私说明：不采集/不分享实时位置。
      final privacyBtn = find.byKey(const ValueKey('travel-privacy-btn'));
      await tester.ensureVisible(privacyBtn);
      await tester.pumpAndSettle();
      await tester.tap(privacyBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-privacy-sheet')), findsOneWidget);
      expect(find.textContaining('实时位置'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('travel-privacy-ok')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-privacy-sheet')), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
