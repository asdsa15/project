// 足迹地图 v1.9（方案 §3 B4）自动化验收：
// 1) 纯函数：haversine 里程 / 年度配色 / 街道图样式 URL / WGS-84 GeoJSON / 最近城市命中；
// 2) 自绘足迹视图 TravelFootprintView：统计条、省市标记、点城市回调、未点亮省份弹层「去点亮」；
// 3) OpenFreeMap 街道图 TravelStreetMap：注入 builder 捕获配置（WGS-84 不纠偏）、
//    测试环境自动降级占位、缩放按钮 / 署名；
// 4) TravelInteractiveMap：街道图图层使用传入 builder 时配置正确、默认足迹视图不联网。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maplibre_gl/maplibre_gl.dart' show MapLibreMap;
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/china_geo.dart';
import 'package:lifeos_app/utils/footprint.dart';
import 'package:lifeos_app/widgets/travel_footprint_view.dart';
import 'package:lifeos_app/widgets/travel_interactive_map.dart';
import 'package:lifeos_app/widgets/travel_street_map.dart';

class _SilentClient extends LifeOsApiClient {
  _SilentClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: '');
}

class _FakeAppState extends AppState {
  _FakeAppState(List<Map<String, dynamic>> tripsInit) {
    trips = tripsInit;
  }

  final _SilentClient _client = _SilentClient();

  @override
  LifeOsApiClient get client => _client;

  @override
  Future<void> syncAll() async {}

  @override
  Future<void> upsertLocalResource(String resource, Map<String, dynamic> row) async {}

  @override
  Future<void> deleteItem(String resource, String id) async {}
}

Map<String, dynamic> _trip(
  String id,
  String city,
  String province,
  String start,
  String end, {
  String? notes,
}) =>
    {
      'id': id,
      'city_name': city,
      'province': province,
      'start_date': start,
      'end_date': end,
      'notes': notes ?? '',
      'visibility': 'family',
      'photo_urls_json': '[]',
    };

List<Map<String, dynamic>> _sampleTrips() => [
      _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05', notes: '熊猫基地'),
      _trip('t2', '阿坝', '四川', '2025-10-02', '2025-10-04', notes: '九寨沟'),
      _trip('t3', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: '西湖'),
    ];

TravelCityMarks _sampleMarks([List<Map<String, dynamic>>? trips]) => buildTravelCityMarks(
      trips: trips ?? _sampleTrips(),
      knownProvinceShortNames: kTravelKnownProvinceShortNames,
    );

void main() {
  // 地图资产在 testWidgets 的 FakeAsync 区域里加载会挂起，先在真实事件循环里预热。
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

  Widget wrap(Widget child, {ThemeData? theme}) => MaterialApp(
        theme: theme ?? ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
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

  group('v1.9 纯函数：里程 / 年份色 / 街道图配置', () {
    test('haversineKm：北京→上海约 1067km，同点 0，非法坐标 0', () {
      final km = haversineKm(39.9042, 116.4074, 31.2304, 121.4737);
      expect(km, closeTo(1067, 20));
      expect(haversineKm(30.2741, 120.1551, 30.2741, 120.1551), 0);
      expect(haversineKm(double.nan, 120, 30, 120), 0);
    });

    test('travelMileageKm：年度航线按相邻节点 haversine 累加', () {
      final marks = _sampleMarks([
        _trip('a', '北京', '北京', '2026-01-01', '2026-01-03'),
        _trip('b', '上海', '上海', '2026-01-05', '2026-01-07'),
      ]);
      expect(marks.routes.length, 1);
      final km = travelMileageKm(marks.routes);
      expect(km, closeTo(1067, 20));
      expect(travelMileageKm(const []), 0);
      // 多段航线累加（北京→上海→杭州）。
      final multi = _sampleMarks([
        _trip('a', '北京', '北京', '2026-01-01', '2026-01-03'),
        _trip('b', '上海', '上海', '2026-01-05', '2026-01-07'),
        _trip('c', '杭州', '浙江', '2026-01-09', '2026-01-11'),
      ]);
      expect(travelMileageKm(multi.routes), greaterThan(km + 100));
    });

    test('年度配色：按年份稳定取色；latestTripYear 取最近一次出行年份', () {
      expect(travelYearColor(2026), kTravelYearPalette[2026 % kTravelYearPalette.length]);
      expect(travelYearColor(2026), travelYearColor(2026));
      expect(travelYearColor(2026), isNot(travelYearColor(2025)));
      expect(travelYearColor(0), const Color(0xFF64748B));
      final marks = _sampleMarks();
      expect(latestTripYear(marks.pins.firstWhere((c) => c.name == '杭州')), 2026);
      expect(latestTripYear(marks.pins.firstWhere((c) => c.name == '成都')), 2026);
      final noDate = _sampleMarks([_trip('x', '杭州', '浙江', '', '')]);
      expect(latestTripYear(noDate.pins.single), 0);
    });

    test('formatFootprintStats：点亮 X 省 · Y 城 · 里程 Z km · 足迹 P%（可带年份）', () {
      expect(
        formatFootprintStats(litProvinces: 2, cities: 3, mileageKm: 1234.56, percent: 6),
        '点亮 2 省 · 3 城 · 里程 1235 km · 足迹 6%',
      );
      expect(
        formatFootprintStats(litProvinces: 1, cities: 1, mileageKm: 0, percent: 3, year: 2025),
        '点亮 1 省 · 1 城 · 里程 0 km · 足迹 3% · 2025 年',
      );
      expect(
        formatFootprintStats(litProvinces: 0, cities: 0, mileageKm: 0.4, percent: 0),
        '点亮 0 省 · 0 城 · 里程 0.4 km · 足迹 0%',
      );
    });

    test('街道图样式 URL：浅色 OpenFreeMap liberty、暗色 dark（免 Key、https、已验证 200）', () {
      expect(streetMapStyleUrl(dark: false), kOpenFreeMapLibertyStyleUrl);
      expect(streetMapStyleUrl(dark: true), kOpenFreeMapDarkStyleUrl);
      expect(streetMapStyleUrl(dark: false), 'https://tiles.openfreemap.org/styles/liberty');
      expect(streetMapStyleUrl(dark: true), 'https://tiles.openfreemap.org/styles/dark');
      expect(kOpenFreeMapPositronStyleUrl, contains('openfreemap.org/styles'));
      final cfg = buildStreetMapConfig(marks: _sampleMarks(), dark: false);
      expect(cfg.styleUrl, kOpenFreeMapLibertyStyleUrl);
      expect(buildStreetMapConfig(marks: _sampleMarks(), dark: true).styleUrl, kOpenFreeMapDarkStyleUrl);
    });

    test('街道图 GeoJSON：城市点与航线都是 WGS-84 原始坐标（lng,lat），不做 GCJ-02 偏移', () {
      final marks = _sampleMarks();
      final geojson = buildStreetMapGeoJson(pins: marks.pins, routes: marks.routes);
      expect(geojson['type'], 'FeatureCollection');
      final features = (geojson['features'] as List).cast<Map<String, dynamic>>();
      expect(features.length, 3, reason: '2 个城市点 + 1 条航线');
      final hz = features.firstWhere((f) => (f['properties'] as Map)['key'] == '浙江|杭州');
      expect((hz['geometry'] as Map)['type'], 'Point');
      final hzCoords = ((hz['geometry'] as Map)['coordinates'] as List).cast<num>();
      // 杭州内置坐标 WGS-84（30.2741, 120.1551）→ GeoJSON [lng, lat]，未经 GCJ 偏移。
      expect(hzCoords[0], closeTo(120.1551, 1e-6));
      expect(hzCoords[1], closeTo(30.2741, 1e-6));
      expect(hz['properties']['name'], '杭州');
      expect(hz['properties']['color'], matches(RegExp(r'^#[0-9a-f]{6}$')));
      expect(hz['properties']['year'], 2026);

      final route = features.firstWhere((f) => (f['geometry'] as Map)['type'] == 'LineString');
      expect(route['properties']['year'], 2026);
      final routeCoords = ((route['geometry'] as Map)['coordinates'] as List).cast<List>();
      expect(routeCoords.length, 2);
      expect((routeCoords.first[0] as num), closeTo(120.1551, 1e-6));
      expect((routeCoords.first[1] as num), closeTo(30.2741, 1e-6));
      expect((routeCoords.last[0] as num), closeTo(104.0668, 1e-6));
      expect((routeCoords.last[1] as num), closeTo(30.5728, 1e-6));
    });

    test('nearestStreetCity：点击附近城市命中最近者，远海 / 空白返回 null', () {
      final marks = _sampleMarks();
      final hit = nearestStreetCity(marks.pins, 30.28, 120.16);
      expect(hit?.name, '杭州');
      final near = nearestStreetCity(marks.pins, 30.3, 120.17, maxKm: 50);
      expect(near?.name, '杭州');
      expect(nearestStreetCity(marks.pins, 0.0, 0.0), isNull);
      expect(nearestStreetCity(marks.pins, 30.3, 120.17, maxKm: 0.001), isNull);
    });
  });

  group('v1.9 TravelFootprintView 自绘足迹视图', () {
    Future<void> pumpView(
      WidgetTester tester, {
      required TravelCityMarks marks,
      List<Map<String, dynamic>>? trips,
      ValueChanged<TravelCityMark>? onCityTap,
      VoidCallback? onAddTrip,
      ThemeData? theme,
    }) async {
      await tester.pumpWidget(wrap(
        TravelFootprintView(
          trips: trips ?? _sampleTrips(),
          marks: marks,
          knownProvinceShortNames: kTravelKnownProvinceShortNames,
          onCityTap: onCityTap,
          onAddTrip: onAddTrip,
          disableAnimations: true,
        ),
        theme: theme,
      ));
      await settleGeo(tester);
    }

    testWidgets('统计条 + 已点亮 / 未点亮省份标记 + 城市光点；点击城市触发 onCityTap', (tester) async {
      final marks = _sampleMarks();
      final tapped = <String>[];
      await pumpView(tester, marks: marks, onCityTap: (c) => tapped.add(c.key));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);

      final stats = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-stats'))).data!;
      expect(
        stats,
        formatFootprintStats(
          litProvinces: 2,
          cities: 3,
          mileageKm: travelMileageKm(marks.routes),
          percent: 6,
        ),
      );

      // 34 个省份都有可点标记；点亮 / 未点亮都在。
      expect(find.byKey(const ValueKey('travel-footprint-province-浙江')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-province-新疆')), findsOneWidget);
      // 城市光点（WGS-84 投影）：杭州 / 成都；无坐标阿坝不上图。
      expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-city-四川|成都')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-city-?|四川|阿坝')), findsNothing);

      // 城市光点按 WGS-84 原始坐标投影（与 china_geo.projectLonLat 一致）。
      final canvasRect = tester.getRect(find.byKey(const ValueKey('travel-footprint-canvas')));
      final cityRect = tester.getRect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')));
      final projected = projectLonLat(const Offset(120.1551, 30.2741), canvasRect.size);
      // 光点标记 Positioned(left: pos.dx - 30, top: pos.dy - 9)，光点中心在框内 (30, 9)。
      expect(cityRect.left + 30, closeTo(canvasRect.left + projected.dx, 1.0));
      expect(cityRect.top + 9, closeTo(canvasRect.top + projected.dy, 1.0));

      // 点城市光点 → onCityTap。
      await tester.tap(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')));
      await tester.pump();
      expect(tapped, ['浙江|杭州']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点未点亮省份 → 省份足迹弹层（尚未点亮）→「去点亮」触发 onAddTrip', (tester) async {
      final marks = _sampleMarks();
      var addCount = 0;
      await pumpView(tester, marks: marks, onAddTrip: () => addCount++);

      await tester.tap(find.byKey(const ValueKey('travel-footprint-province-新疆')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-footprint-province-sheet')), findsOneWidget);
      final title = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-province-title'))).data!;
      expect(title, contains('新疆'));
      expect(title, contains('尚未点亮'));
      expect(find.text('去点亮'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('travel-footprint-province-go')));
      await tester.pumpAndSettle();
      expect(addCount, 1);
      expect(find.byKey(const ValueKey('travel-footprint-province-sheet')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('定位全部（重置视图）可用；深色主题下正常渲染；空行程统计为 0', (tester) async {
      final key = GlobalKey<TravelFootprintViewState>();
      final emptyTrips = <Map<String, dynamic>>[];
      final emptyMarks = _sampleMarks(emptyTrips);
      await tester.pumpWidget(wrap(
        TravelFootprintView(
          key: key,
          trips: emptyTrips,
          marks: emptyMarks,
          knownProvinceShortNames: kTravelKnownProvinceShortNames,
          disableAnimations: true,
        ),
        theme: ThemeData(useMaterial3: true, brightness: Brightness.dark, colorSchemeSeed: const Color(0xFF0F766E)),
      ));
      await settleGeo(tester);
      expect(tester.takeException(), isNull);
      final stats = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-stats'))).data!;
      expect(stats, '点亮 0 省 · 0 城 · 里程 0 km · 足迹 0%');
      expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsNothing);
      // 缩放 / 平移（InteractiveViewer）存在，重置不抛异常。
      expect(find.byType(InteractiveViewer), findsWidgets);
      key.currentState!.resetView();
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('v1.9 TravelStreetMap OpenFreeMap 矢量街道图', () {
    testWidgets('注入 mapBuilder：捕获样式 URL 与 WGS-84 坐标；保留缩放按钮与弱化署名', (tester) async {
      final marks = _sampleMarks();
      StreetMapConfig? captured;
      final tapped = <String>[];
      await tester.pumpWidget(wrap(TravelStreetMap(
        marks: marks,
        onCityTap: (c) => tapped.add(c.key),
        mapBuilder: (context, config) {
          captured = config;
          return const ColoredBox(key: ValueKey('fake-street-map'), color: Color(0xFFEEEEEE));
        },
      )));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-street-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('fake-street-map')), findsOneWidget);
      expect(find.byType(MapLibreMap), findsNothing, reason: '注入 builder 时不应初始化原生 PlatformView');

      expect(captured, isNotNull);
      expect(captured!.styleUrl, 'https://tiles.openfreemap.org/styles/liberty');
      expect(captured!.styleUrl, contains('openfreemap.org'));
      // GeoJSON 坐标保持 WGS-84（杭州 120.1551, 30.2741；不转 GCJ-02）。
      final features = (captured!.geoJson['features'] as List).cast<Map<String, dynamic>>();
      final hz = features.firstWhere((f) => (f['properties'] as Map)['key'] == '浙江|杭州');
      final coords = ((hz['geometry'] as Map)['coordinates'] as List).cast<num>();
      expect(coords[0], closeTo(120.1551, 1e-6));
      expect(coords[1], closeTo(30.2741, 1e-6));

      // 街道图保留最小缩放按钮 + 弱化署名。
      expect(find.byKey(const ValueKey('travel-street-zoom-in')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-street-zoom-out')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-street-attribution')), findsOneWidget);
      expect(find.text('© OpenFreeMap · OpenStreetMap'), findsOneWidget);
      // 无控制器时点缩放按钮不抛异常。
      await tester.tap(find.byKey(const ValueKey('travel-street-zoom-in')));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tapped, isEmpty);
    });

    testWidgets('暗色主题：街道图配置选 OpenFreeMap dark 样式', (tester) async {
      StreetMapConfig? captured;
      await tester.pumpWidget(wrap(
        TravelStreetMap(
          marks: _sampleMarks(),
          dark: true,
          mapBuilder: (context, config) {
            captured = config;
            return const SizedBox.expand(key: ValueKey('fake-street-map'));
          },
        ),
        theme: ThemeData(useMaterial3: true, brightness: Brightness.dark, colorSchemeSeed: const Color(0xFF0F766E)),
      ));
      await tester.pump();
      expect(captured!.dark, isTrue);
      expect(captured!.styleUrl, 'https://tiles.openfreemap.org/styles/dark');
      expect(tester.takeException(), isNull);
    });

    testWidgets('测试环境 / 非手机平台：不初始化原生 MapLibre，自动降级占位不崩溃', (tester) async {
      await tester.pumpWidget(wrap(TravelStreetMap(marks: _sampleMarks())));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-street-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-street-fallback')), findsOneWidget);
      expect(find.byType(MapLibreMap), findsNothing);
      expect(find.text('矢量街道图'), findsOneWidget);
      expect(find.textContaining('2 座城市'), findsOneWidget);
    });
  });

  group('v1.9 TravelInteractiveMap 图层联动', () {
    testWidgets('街道图图层注入 builder：捕获 OpenFreeMap 配置（WGS-84），默认图层仍足迹视图', (tester) async {
      final state = _FakeAppState(_sampleTrips());
      addTearDown(state.dispose);
      StreetMapConfig? captured;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: Scaffold(
          body: TravelInteractiveMap(
            state: state,
            trips: _sampleTrips(),
            knownProvinceShortNames: kTravelKnownProvinceShortNames,
            initialStyle: TravelMapStyle.street,
            disableAnimations: true,
            streetMapBuilder: (context, config) {
              captured = config;
              return const ColoredBox(key: ValueKey('fake-street-map'), color: Color(0xFFEEEEEE));
            },
          ),
        ),
      ));
      await settleGeo(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-street-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('fake-street-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsNothing);
      expect(captured!.styleUrl, kOpenFreeMapLibertyStyleUrl);
      final features = (captured!.geoJson['features'] as List).cast<Map<String, dynamic>>();
      final hz = features.firstWhere((f) => (f['properties'] as Map)['key'] == '浙江|杭州');
      final coords = ((hz['geometry'] as Map)['coordinates'] as List).cast<num>();
      expect(coords[0], closeTo(120.1551, 1e-6));
      expect(coords[1], closeTo(30.2741, 1e-6));
      // 顶层控件仍只有定位全部 + 图层（不重复出现地图 App 控件）。
      expect(find.byKey(const ValueKey('travel-locate-all')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-map-style')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-fab')), findsNothing);
    });

    testWidgets('默认图层为足迹视图：点亮省份统计条存在，切到街道图回退占位正常', (tester) async {
      final state = _FakeAppState(_sampleTrips());
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: Scaffold(
          body: TravelInteractiveMap(
            state: state,
            trips: _sampleTrips(),
            knownProvinceShortNames: kTravelKnownProvinceShortNames,
            disableAnimations: true,
          ),
        ),
      ));
      await settleGeo(tester);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-stats')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('travel-map-style')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('travel-layer-street')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-street-map')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-street-fallback')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
