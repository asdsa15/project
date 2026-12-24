// 足迹地图 v1.8 / v1.9（方案 §2.5C + §3 B4）自动化验收：
// 1) 默认自绘省级足迹视图（无瓦片 / 无版权角标 / 无缩放按钮；统计条 + 省/市可点标记）；
// 2) 图层弹层切换：足迹视图 → 街道图（OpenFreeMap 矢量，测试环境占位）→ 高德矢量（浅/暗）
//    → 卫星图 → 离线地图 → 回足迹视图；
// 3) 坐标口径：城市标记与航线保持 WGS-84 原始坐标；只有高德图层转 GCJ-02；
// 4) 三段式 DraggableScrollableSheet 16% / 45% / 88%；
// 5) 筛选条（全家 / 我 / 选成员）+ 年份下拉；单行不折行；
// 6) 定位全部 / 图层入口 / 唯一 FAB「点亮城市」；
// 7) 点击城市 → 抽屉展开到 88% + 城市故事；高德瓦片失败自动降级离线（TravelMapView）；
// 8) 无坐标城市：不进地图、不丢统计、可在城市清单里点开故事。
import 'dart:convert';

import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/coord_transform.dart';
import 'package:lifeos_app/widgets/travel_footprint_view.dart';
import 'package:lifeos_app/widgets/travel_interactive_map.dart';
import 'package:lifeos_app/widgets/travel_map_view.dart';

// 1x1 透明 PNG：测试里所有瓦片都从内存解码，不发任何 HTTP 请求。
final Uint8List _kTransparentTile = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

class _FakeTileProvider extends TileProvider {
  int requested = 0;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    requested++;
    return MemoryImage(_kTransparentTile);
  }
}

// 永远失败的瓦片：模拟断网 / 瓦片服务不可用。
class _AlwaysFailImage extends ImageProvider<_AlwaysFailImage> {
  const _AlwaysFailImage(this.id);

  final int id;

  @override
  Future<_AlwaysFailImage> obtainKey(ImageConfiguration configuration) => SynchronousFuture<_AlwaysFailImage>(this);

  @override
  ImageStreamCompleter loadImage(_AlwaysFailImage key, ImageDecoderCallback decode) {
    return OneFrameImageStreamCompleter(Future<ImageInfo>.error(StateError('offline tile #$id')));
  }
}

class _FailingTileProvider extends TileProvider {
  /// 模拟断网：为 true 时所有瓦片请求失败；置为 false 即模拟网络恢复。
  bool offline = true;
  int requested = 0;

  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) {
    final id = requested++;
    return offline ? _AlwaysFailImage(id) : MemoryImage(_kTransparentTile);
  }
}

class _SilentClient extends LifeOsApiClient {
  _SilentClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: '');
}

class _FakeAppState extends AppState {
  _FakeAppState(
    List<Map<String, dynamic>> tripsInit, {
    List<Map<String, dynamic>> members = const [],
    Map<String, dynamic>? me,
    List<Map<String, dynamic>> participants = const [],
  }) {
    trips = tripsInit;
    familyMembers = [...members];
    currentMember = me;
    tripParticipants = [...participants];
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
  String visibility = 'family',
}) =>
    {
      'id': id,
      'city_name': city,
      'province': province,
      'start_date': start,
      'end_date': end,
      'notes': notes ?? '',
      'visibility': visibility,
      'photo_urls_json': '[]',
    };

// 三城：成都 / 阿坝（同属四川；阿坝不在内置坐标表 → 无坐标城市）+ 杭州（浙江）。
List<Map<String, dynamic>> _sampleTrips() => [
      _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05', notes: '熊猫基地'),
      _trip('t2', '阿坝', '四川', '2025-10-02', '2025-10-04', notes: '九寨沟'),
      _trip('t3', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: '西湖'),
    ];

// 单城：保证城市光点 / Pin 可点。
List<Map<String, dynamic>> _hangzhouOnly() => [
      _trip('h1', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: '西湖边的春天'),
    ];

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

  Widget wrapPage(
    AppState state, {
    TileProvider? tileProvider,
    TravelMapStyle? initialStyle,
    bool disableAnimations = true,
    Brightness brightness = Brightness.light,
  }) =>
      MaterialApp(
        theme: ThemeData(useMaterial3: true, brightness: brightness, colorSchemeSeed: const Color(0xFF0F766E)),
        home: TravelPage(
          initialSphereMode: false,
          state: state,
          tileProvider: tileProvider,
          initialStyle: initialStyle,
          disableMapAnimations: disableAnimations,
        ),
      );

  Future<void> pumpPage(
    WidgetTester tester,
    AppState state, {
    TileProvider? tileProvider,
    TravelMapStyle? initialStyle,
    Brightness brightness = Brightness.light,
  }) async {
    await tester.pumpWidget(wrapPage(
      state,
      tileProvider: tileProvider,
      initialStyle: initialStyle,
      brightness: brightness,
    ));
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 140));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 400));
  }

  // 打开右上角「图层」并选择某一层（可 settle 的图层：足迹 / 街道 / 高德 / 卫星）。
  Future<void> pickLayer(WidgetTester tester, String layerKey) async {
    await tester.tap(find.byKey(const ValueKey('travel-map-style')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-layer-sheet')), findsOneWidget);
    await tester.tap(find.byKey(ValueKey(layerKey)));
    await tester.pumpAndSettle();
  }

  // 抽屉把手：点一次在三段（16% / 45% / 88%）之间切换。固定 pump 而不 pumpAndSettle：
  // 离线降级时 TravelMapView 画布有持续呼吸动画，pumpAndSettle 永远不会稳定。
  Future<void> tapHandle(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('travel-sheet-handle')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
  }

  double sheetTop(WidgetTester tester) => tester.getRect(find.byKey(const ValueKey('travel-sheet-handle'))).top;

  testWidgets('v19 默认自绘足迹视图：省/市标记 + 统计条 + 无瓦片无地图软件元素 + 三段抽屉 16/45/88', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    final tiles = _FakeTileProvider();
    await pumpPage(tester, state, tileProvider: tiles);
    expect(tester.takeException(), isNull);

    // 1) 默认是自绘足迹视图：不挂 flutter_map / 瓦片层 / 离线画布，不发起任何瓦片请求。
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);
    expect(find.byType(FlutterMap), findsNothing);
    expect(find.byKey(const ValueKey('travel-offline-map')), findsNothing);
    expect(tiles.requested, 0, reason: '默认足迹视图完全离线，不请求瓦片');

    // 2) 顶部统计条：点亮 X 省 · Y 城 · 里程 km · 足迹 %。
    final marks = buildTravelCityMarks(trips: _sampleTrips(), knownProvinceShortNames: kTravelKnownProvinceShortNames);
    final expectedStats = formatFootprintStats(
      litProvinces: 2,
      cities: 3,
      mileageKm: travelMileageKm(marks.routes),
      percent: 6,
    );
    final statsFinder = find.byKey(const ValueKey('travel-footprint-stats'));
    expect(statsFinder, findsOneWidget);
    final statsText = tester.widget<Text>(statsFinder).data!;
    expect(statsText, expectedStats);
    expect(statsText, contains('点亮 2 省 · 3 城'));
    expect(statsText, contains('里程'));
    expect(statsText, contains(' km'));
    expect(statsText, contains('足迹 6%'));

    // 3) 省 / 市标记：点亮省与未点亮省都有可点区域；城市光点按 WGS-84 投影（无坐标城市不上图）。
    expect(find.byKey(const ValueKey('travel-footprint-province-浙江')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-province-四川')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-province-新疆')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-四川|成都')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-?|四川|阿坝')), findsNothing);

    // 4) 没有地图 App 的版权角标 / 缩放按钮；只有「定位全部」+「图层」两个按钮 + 唯一 FAB。
    expect(find.text('© 高德地图'), findsNothing);
    expect(find.textContaining('OpenFreeMap'), findsNothing);
    expect(find.byKey(const ValueKey('travel-street-zoom-in')), findsNothing);
    expect(find.byKey(const ValueKey('travel-locate-all')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-map-style')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-quick-add')), findsNothing);
    expect(find.text('+ 点亮'), findsNothing);
    expect(find.byKey(const ValueKey('travel-fab')), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);

    // 5) 收起 16%：概览「点亮 2 省 · 3 城」+ 进度环 6%。
    expect(sheetTop(tester), closeTo(800 * (1 - 0.16), 2.0));
    expect(find.byKey(const ValueKey('travel-sheet')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-sheet-summary-title'))).data, '点亮 2 省 · 3 城');
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-sheet-percent'))).data, '6%');
    expect(find.byKey(const ValueKey('travel-sheet-ring')), findsOneWidget);

    // 6) 点一次把手 → 半展开 45%：筛选条（全家 / 我 / 选成员）+ 年份下拉出现。
    await tapHandle(tester);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.45), 2.0));
    expect(find.byKey(const ValueKey('travel-scope-all')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-scope-mine')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-scope-members')), findsOneWidget);
    expect(find.text('全家'), findsOneWidget);
    expect(find.text('我'), findsOneWidget);
    expect(find.text('选成员'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-dropdown')), findsOneWidget);
    expect(find.text('全部年份'), findsOneWidget);

    // 7) 再点一次把手 → 全展开 88%：完整时间轴 / 足迹管理都在。
    await tapHandle(tester);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.88), 2.0));
    expect(find.text('熊猫基地'), findsWidgets);
    expect(find.text('九寨沟'), findsWidgets);
    expect(find.text('西湖'), findsWidgets);
    expect(find.byKey(const ValueKey('travel-stats')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-fab')), findsOneWidget);

    // 8) 年份下拉：选 2025 只留阿坝；足迹统计条同步显示「点亮 1 省 · 1 城 · … · 2025 年」。
    await tester.tap(find.byKey(const ValueKey('travel-year-dropdown')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-year-all')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2026')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2025')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('travel-year-2025')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-year-current'))).data, '2025年');
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-sheet-summary-title'))).data, '点亮 1 省 · 1 城');
    final stats2025 = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-stats'))).data!;
    expect(stats2025, contains('点亮 1 省 · 1 城'));
    expect(stats2025, contains('2025 年'));
    expect(find.text('九寨沟'), findsWidgets);
    expect(find.text('熊猫基地'), findsNothing);
    // 阿坝无坐标 → 地图上没有城市光点，但省份（四川）仍点亮。
    expect(find.byKey(const ValueKey('travel-footprint-city-四川|成都')), findsNothing);
    expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsNothing);

    // 9) 点把手回收到 16%（三段循环）。
    await tapHandle(tester);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.16), 2.0));
  });

  testWidgets('v19 图层弹层：足迹视图 → 街道图(OpenFreeMap) → 高德矢量(GCJ) → 卫星图 → 离线 → 足迹视图', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    final tiles = _FakeTileProvider();
    await pumpPage(tester, state, tileProvider: tiles);
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);

    // 1) 图层弹层包含 5 个选项。
    await tester.tap(find.byKey(const ValueKey('travel-map-style')));
    await tester.pumpAndSettle();
    expect(find.text('选择图层'), findsOneWidget);
    for (final k in [
      'travel-layer-footprint',
      'travel-layer-street',
      'travel-layer-amap',
      'travel-layer-satellite',
      'travel-layer-offline',
    ]) {
      expect(find.byKey(ValueKey(k)), findsOneWidget);
    }
    expect(find.text('足迹视图'), findsOneWidget);
    expect(find.text('街道图'), findsOneWidget);
    expect(find.text('高德矢量'), findsOneWidget);
    expect(find.text('卫星图'), findsOneWidget);
    expect(find.text('离线地图'), findsOneWidget);
    // 关闭弹层（点遮罩 / 返回）→ 仍为足迹视图。
    await tester.tapAt(const Offset(180, 60));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);

    // 2) 街道图：测试环境降级占位（不初始化原生 PlatformView），不挂 flutter_map / 瓦片。
    await pickLayer(tester, 'travel-layer-street');
    expect(find.byKey(const ValueKey('travel-street-map')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-street-fallback')), findsOneWidget);
    expect(find.textContaining('OpenFreeMap'), findsWidgets);
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsNothing);
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);
    expect(tiles.requested, 0);
    expect(tester.takeException(), isNull);

    // 3) 高德矢量：浅色主题 → 高德浅色矢量瓦片（免 Key、GCJ-02 纠偏）。
    await pickLayer(tester, 'travel-layer-amap');
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-street-map')), findsNothing);
    final tileLayer = tester.widget<TileLayer>(find.byKey(const ValueKey('travel-tile-layer-light')));
    expect(tileLayer.urlTemplate, contains('autonavi.com'));
    expect(tileLayer.urlTemplate, contains('style=8'));
    expect(tileLayer.urlTemplate, isNot(contains('cartocdn')));
    expect(tileLayer.subdomains, ['1', '2', '3', '4']);
    expect(tileLayer.tileProvider, same(tiles));
    expect(tiles.requested, greaterThan(0), reason: '注入的本地瓦片应被真实请求（不联网）');
    expect(find.byKey(const ValueKey('travel-tile-dark-filter')), findsNothing);
    expect(find.byKey(const ValueKey('travel-cluster-layer')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-routes-layer')), findsOneWidget);
    expect(find.text('© 高德地图'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-pin-浙江|杭州')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-offline-map')), findsNothing);

    // 4) 卫星图（高德影像）。
    await pickLayer(tester, 'travel-layer-satellite');
    final satelliteTile = tester.widget<TileLayer>(find.byKey(const ValueKey('travel-tile-layer-satellite')));
    expect(satelliteTile.urlTemplate, contains('webst0{s}.is.autonavi.com'));
    expect(satelliteTile.urlTemplate, contains('style=6'));
    expect(find.byKey(const ValueKey('travel-tile-dark-filter')), findsNothing);
    expect(find.byKey(const ValueKey('travel-offline-map')), findsNothing);

    // 5) 离线：不挂瓦片层，叠离线画布 TravelMapView（画布自带持续呼吸动画，不能用 pumpAndSettle）。
    await tester.tap(find.byKey(const ValueKey('travel-map-style')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('travel-layer-offline')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('travel-tile-layer-satellite')), findsNothing);
    expect(find.byKey(const ValueKey('travel-tile-layer-offline')), findsNothing);
    expect(find.byKey(const ValueKey('travel-offline-map')), findsOneWidget);
    expect(find.byType(TravelMapView), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsOneWidget);

    // 6) 回到足迹视图：离线画布 / 提示消失，无瓦片。
    await tester.tap(find.byKey(const ValueKey('travel-map-style')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('travel-layer-footprint')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-offline-map')), findsNothing);
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsNothing);
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v18.1 高德暗色：暗色主题选高德矢量 → 复用高德瓦片 + 暗色矩阵 ColorFiltered', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    final tiles = _FakeTileProvider();
    await pumpPage(tester, state, tileProvider: tiles, brightness: Brightness.dark);
    // 默认仍是足迹视图（深色主题也默认自绘视图）。
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);

    await pickLayer(tester, 'travel-layer-amap');
    expect(find.byKey(const ValueKey('travel-tile-layer-dark')), findsOneWidget);
    final darkTile = tester.widget<TileLayer>(find.byKey(const ValueKey('travel-tile-layer-dark')));
    expect(darkTile.urlTemplate, contains('autonavi.com'));
    expect(darkTile.urlTemplate, contains('style=8'));
    expect(darkTile.urlTemplate, isNot(contains('cartocdn')));
    expect(find.byKey(const ValueKey('travel-tile-dark-filter')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-tile-layer-light')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v18 定位全部（高德图层）：MapController 相机飞入城市并使用 GCJ-02 坐标', (tester) async {
    final state = _FakeAppState(_hangzhouOnly());
    addTearDown(state.dispose);
    final controller = MapController();
    addTearDown(controller.dispose);
    final tiles = _FakeTileProvider();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TravelInteractiveMap(
            state: state,
            trips: _hangzhouOnly(),
            knownProvinceShortNames: kTravelKnownProvinceShortNames,
            initialStyle: TravelMapStyle.light,
            tileProvider: tiles,
            mapController: controller,
            disableAnimations: true,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('travel-pin-浙江|杭州')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('travel-locate-all')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // 定位到全部：单城 → 相机居中杭州并放大到 10 级；高德图层使用 GCJ-02 纠偏坐标。
    expect(controller.camera.center.latitude, closeTo(30.27, 0.1));
    expect(controller.camera.center.longitude, closeTo(120.15, 0.1));
    expect(controller.camera.zoom, closeTo(10.0, 0.01));
    expect((controller.camera.center.latitude - 30.2741).abs(), greaterThan(0.0005), reason: '高德图层应做 GCJ-02 纠偏');
    final gcj = wgs84ToGcj02(30.2741, 120.1551);
    expect(controller.camera.center.latitude, closeTo(gcj.$1, 1e-4));
    expect(controller.camera.center.longitude, closeTo(gcj.$2, 1e-4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('v19 点击自绘足迹城市光点：抽屉展开到 88% 并展示该城市故事（不挂地图瓦片）', (tester) async {
    final state = _FakeAppState(_hangzhouOnly());
    addTearDown(state.dispose);
    await pumpPage(tester, state, tileProvider: _FakeTileProvider());
    expect(tester.takeException(), isNull);

    final dot = find.byKey(const ValueKey('travel-footprint-city-浙江|杭州'));
    expect(dot, findsOneWidget);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.16), 2.0));

    await tester.tap(dot);
    await tester.pumpAndSettle();

    // 抽屉展开到 88% 并切到该城市故事。
    expect(sheetTop(tester), closeTo(800 * (1 - 0.88), 2.0));
    expect(find.byKey(const ValueKey('travel-city-story')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-city-story-name'))).data, '杭州');
    expect(find.text('西湖边的春天'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);

    // 选中城市后光点仍在，关闭城市故事 → 回到时间轴。
    await tester.tap(find.byKey(const ValueKey('travel-city-story-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-city-story')), findsNothing);
    expect(find.text('西湖边的春天'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v19 点击未点亮省份：弹出省份足迹弹层，「去点亮」打开全屏编辑器', (tester) async {
    final state = _FakeAppState(_hangzhouOnly());
    addTearDown(state.dispose);
    await pumpPage(tester, state, tileProvider: _FakeTileProvider());
    expect(tester.takeException(), isNull);

    // 新疆未点亮、标注点孤立，点它 → 省份弹层。
    await tester.tap(find.byKey(const ValueKey('travel-footprint-province-新疆')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-footprint-province-sheet')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-province-title'))).data, contains('尚未点亮'));
    expect(find.text('去点亮'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('travel-footprint-province-go')));
    await tester.pumpAndSettle();
    expect(find.text('保存足迹'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v18 高德图层点击城市 Pin：相机飞入居中（GCJ-02）+ 抽屉展开到 88% + 城市故事', (tester) async {
    final state = _FakeAppState(_hangzhouOnly());
    addTearDown(state.dispose);
    final tiles = _FakeTileProvider();
    await pumpPage(tester, state, tileProvider: tiles, initialStyle: TravelMapStyle.light);

    expect(tester.takeException(), isNull);
    final pin = find.byKey(const ValueKey('travel-pin-浙江|杭州'));
    expect(pin, findsOneWidget);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.16), 2.0));

    await tester.tap(pin);
    await tester.pumpAndSettle();

    // 抽屉展开到 88% 并切到该城市故事。
    expect(sheetTop(tester), closeTo(800 * (1 - 0.88), 2.0));
    expect(find.byKey(const ValueKey('travel-city-story')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-city-story-name'))).data, '杭州');
    expect(find.text('西湖边的春天'), findsOneWidget);

    // 相机飞入：居中杭州（放大到 ≥ 9.5）；高德图层为 GCJ-02 坐标。
    final camera = MapCamera.of(tester.element(find.byKey(const ValueKey('travel-routes-layer'))));
    expect(camera.center.latitude, closeTo(30.27, 0.05));
    expect(camera.center.longitude, closeTo(120.15, 0.05));
    expect(camera.zoom, greaterThanOrEqualTo(9.5));
    final gcj = wgs84ToGcj02(30.2741, 120.1551);
    expect(camera.center.latitude, closeTo(gcj.$1, 1e-4));
    expect(camera.center.longitude, closeTo(gcj.$2, 1e-4));

    // 关闭城市故事 → 回到时间轴。
    await tester.tap(find.byKey(const ValueKey('travel-city-story-back')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-city-story')), findsNothing);
    expect(find.text('西湖边的春天'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v18 高德瓦片加载失败：自动降级离线地图 TravelMapView，不抛异常，可重试在线底图', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    final failing = _FailingTileProvider();
    await pumpPage(tester, state, tileProvider: failing, initialStyle: TravelMapStyle.light);

    // 失败瓦片达到阈值（默认 3）后自动切换离线画布；多 pump 几帧让错误回调走完。
    // 降级后的离线画布有持续呼吸动画，这里用固定次数 pump 而不是 pumpAndSettle。
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(failing.requested, greaterThanOrEqualTo(3), reason: '在线瓦片确实尝试加载并失败');
    expect(find.byKey(const ValueKey('travel-offline-map')), findsOneWidget);
    expect(find.byType(TravelMapView), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsOneWidget);
    expect(tester.takeException(), isNull, reason: '瓦片失败只能降级，绝不能向上抛异常');

    // 离线降级后：抽屉 / 地图控件 / 城市清单仍然可用；无重复「+ 点亮」，唯一 FAB 仍在。
    expect(find.byKey(const ValueKey('travel-sheet')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-quick-add')), findsNothing);
    expect(find.byKey(const ValueKey('travel-fab')), findsOneWidget);
    await tapHandle(tester);
    await tapHandle(tester);
    expect(find.text('熊猫基地'), findsWidgets);

    // 全展开时抽屉盖住了顶部离线提示条，再点一次把手回收到 16% 才能看到「重试在线底图」。
    await tapHandle(tester);
    expect(sheetTop(tester), closeTo(800 * (1 - 0.16), 2.0));
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsOneWidget);

    // 点「重试在线底图」：重新挂回在线瓦片层。
    failing.offline = false; // 网络恢复
    await tester.tap(find.byKey(const ValueKey('travel-map-retry')));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-offline-map')), findsNothing);
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsNothing);
    expect(find.byKey(const ValueKey('travel-tile-layer-light')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v18 无坐标城市：不崩溃、不进地图光点、总数不丢，可在城市清单点开故事', (tester) async {
    final state = _FakeAppState([
      _trip('h1', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: '西湖边的春天'),
      _trip('u1', '火星基地', '浙江', '2026-04-01', '2026-04-02', notes: '坐标表里没有的地方'),
    ]);
    addTearDown(state.dispose);
    await pumpPage(tester, state, tileProvider: _FakeTileProvider());
    expect(tester.takeException(), isNull);

    // 统计总数保持正确：2 城都算（杭州 + 无坐标的火星基地）。
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-sheet-summary-title'))).data, '点亮 1 省 · 2 城');
    final statsText = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-stats'))).data!;
    expect(statsText, contains('点亮 1 省 · 2 城'));

    // 地图只有杭州光点；火星基地不进光点。
    expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-?|浙江|火星基地')), findsNothing);

    // 全展开 → 城市清单里有火星基地（未定位样式），点它只打开故事、不移动地图。
    await tapHandle(tester);
    await tapHandle(tester);
    expect(find.byKey(const ValueKey('travel-city-strip')), findsOneWidget);
    final unlocated = find.byKey(const ValueKey('travel-city-unlocated-?|浙江|火星基地'));
    expect(unlocated, findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-?|浙江|火星基地')), findsNothing);
    await tester.tap(unlocated);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-city-story')), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const ValueKey('travel-city-story-name'))).data, '火星基地');
    expect(find.text('坐标表里没有的地方'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('v19 海外行程：足迹视图城市光点按全球 WGS-84 坐标出现、统计条照常', (tester) async {
    final state = _FakeAppState([
      _trip('h1', '杭州', '浙江', '2026-03-12', '2026-03-14'),
      {
        'id': 'jp1',
        'city_name': '东京',
        'province': '日本',
        'start_date': '2026-07-01',
        'end_date': '2026-07-05',
        'notes': '浅草寺',
        'lat': 35.6762,
        'lng': 139.6503,
      },
    ]);
    addTearDown(state.dispose);
    await pumpPage(tester, state);
    expect(tester.takeException(), isNull);

    expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-city-日本|东京|gps')), findsOneWidget);
    final statsText = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-stats'))).data!;
    // 统计口径与抽屉 summarizeTrips 一致（34 个省级单位内计数）：海外城市上图但不进省市进度。
    expect(statsText, contains('点亮 1 省 · 1 城'));
    // 2026 杭州 → 东京 航线里程 ≈ 1760 km，里程不应为 0。
    expect(statsText, isNot(contains('里程 0 km')));
  });

  testWidgets('v18.1 筛选栏在 360dp 屏宽 / 100% 字号下严格单行不折行', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    await pumpPage(tester, state, tileProvider: _FakeTileProvider());
    await tapHandle(tester);
    expect(tester.takeException(), isNull);

    final all = find.byKey(const ValueKey('travel-scope-all'));
    final mine = find.byKey(const ValueKey('travel-scope-mine'));
    final members = find.byKey(const ValueKey('travel-scope-members'));
    final year = find.byKey(const ValueKey('travel-year-dropdown'));
    expect(all, findsOneWidget);
    expect(mine, findsOneWidget);
    expect(members, findsOneWidget);
    expect(year, findsOneWidget);

    final y0 = tester.getCenter(all).dy;
    for (final f in [mine, members, year]) {
      expect(tester.getCenter(f).dy, closeTo(y0, 3.0), reason: '筛选按钮应在同一行，不折行错位');
    }
    // 顺序从左到右：全家 → 我 → 选成员 → 年份，且互不重叠。
    final rAll = tester.getRect(all);
    final rMine = tester.getRect(mine);
    final rMembers = tester.getRect(members);
    final rYear = tester.getRect(year);
    expect(rAll.right, lessThanOrEqualTo(rMine.left + 0.5));
    expect(rMine.right, lessThanOrEqualTo(rMembers.left + 0.5));
    expect(rMembers.right, lessThanOrEqualTo(rYear.left + 0.5));
    expect(rYear.right, lessThanOrEqualTo(360.0));
    expect(tester.takeException(), isNull);
  });

  group('v19 buildTravelCityMarks 数据派生（WGS-84 规范坐标）', () {
    test('已定位城市各自成 Pin：坐标保持 WGS-84 原始值（不做 GCJ 偏移）；未收录城市归 unlocated；同年多城连成航线', () {
      final marks = buildTravelCityMarks(trips: _sampleTrips(), knownProvinceShortNames: kTravelKnownProvinceShortNames);
      // 成都、杭州在内置坐标表里 → 2 个 Pin；阿坝不在表里且无经纬度 → 归 unlocated，但总数仍是 3。
      expect(marks.pins.length, 2);
      expect(marks.unlocated.length, 1);
      expect(marks.unlocated.single.name, '阿坝');
      expect(marks.all.length, 3);
      expect(marks.all.map((c) => c.name).toSet(), {'成都', '杭州', '阿坝'});
      final chengdu = marks.pins.firstWhere((c) => c.name == '成都');
      expect(chengdu.province, '四川');
      // 规范坐标 = 内置城市表 WGS-84 原值（成都 30.5728, 104.0668；杭州 30.2741, 120.1551）。
      expect(chengdu.lat, closeTo(30.5728, 1e-6));
      expect(chengdu.lng, closeTo(104.0668, 1e-6));
      final hangzhou = marks.pins.firstWhere((c) => c.name == '杭州');
      expect(hangzhou.lat, closeTo(30.2741, 1e-6));
      expect(hangzhou.lng, closeTo(120.1551, 1e-6));
      // 航线节点同样是 WGS-84（高德图层渲染时才转 GCJ-02）。
      final route2026 = marks.routes.single;
      expect(route2026.points.first.latitude, closeTo(30.2741, 1e-6));
      expect(route2026.points.first.longitude, closeTo(120.1551, 1e-6));
      // 2026 年：杭州（03-12 出发）→ 成都（05-01 出发）一条两点航线；2025 年只有无坐标的阿坝 → 不成线。
      expect(marks.routes.length, 1);
      expect(marks.routes.single.year, 2026);
      expect(marks.routes.single.cityKeys, ['浙江|杭州', '四川|成都']);
      expect(marks.routes.single.points.length, 2);
      // 同城多条行程合并成一个 Pin（按 key 去重）。
      final merged = buildTravelCityMarks(
        trips: [
          _trip('a', '杭州', '浙江', '2026-03-12', '2026-03-14'),
          _trip('b', '杭州', '浙江', '2026-04-01', '2026-04-03'),
        ],
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
      );
      expect(merged.pins.length, 1);
      expect(merged.pins.single.tripCount, 2);
      expect(merged.routes, isEmpty, reason: '同城多行程合并后只有一个点，不连成线');
    });

    test('海外行程：合法全球经纬度正常上图（不再被中国矩形过滤）', () {
      final marks = buildTravelCityMarks(
        trips: [
          _trip('h1', '杭州', '浙江', '2026-03-12', '2026-03-14'),
          {
            'id': 'jp1',
            'city_name': '东京',
            'province': '日本',
            'start_date': '2026-07-01',
            'end_date': '2026-07-05',
            'notes': '浅草寺',
            'lat': 35.6762,
            'lng': 139.6503,
          },
          {
            'id': 'fr1',
            'city_name': '巴黎',
            'province': '法国',
            'start_date': '2026-08-01',
            'end_date': '2026-08-04',
            'notes': '卢浮宫',
            'lat': 48.8566,
            'lng': 2.3522,
          },
        ],
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
      );
      final tokyo = marks.pins.firstWhere((c) => c.name == '东京');
      expect(tokyo.located, isTrue);
      expect(tokyo.lat, closeTo(35.6762, 0.02));
      expect(tokyo.lng, closeTo(139.6503, 0.02));
      final paris = marks.pins.firstWhere((c) => c.name == '巴黎');
      expect(paris.located, isTrue);
      expect(paris.lat, closeTo(48.8566, 0.02));
      expect(paris.lng, closeTo(2.3522, 0.02));
      expect(marks.unlocated, isEmpty);
      // 2026 年中国 + 海外城市都在同一年 → 航线跨越国境。
      expect(marks.routes.single.points.length, 3);
    });

    test('坐标纠偏模式：只有高德图层转 GCJ-02；足迹视图 / OpenFreeMap 街道图 / 离线保持 WGS-84 不变', () {
      const lat = 30.2741, lng = 120.1551;
      final gcj = wgs84ToGcj02(lat, lng);
      // 高德矢量 / 暗色 / 卫星：转 GCJ-02（境内偏移数百米）。
      for (final style in [TravelMapStyle.light, TravelMapStyle.dark, TravelMapStyle.satellite]) {
        final c = travelLayerCoord(style, lat, lng);
        expect(c.$1, gcj.$1);
        expect(c.$2, gcj.$2);
        expect((c.$1 - lat).abs(), greaterThan(0.0005), reason: '${style.name} 应做 GCJ-02 纠偏');
        expect((c.$2 - lng).abs(), greaterThan(0.0005), reason: '${style.name} 应做 GCJ-02 纠偏');
      }
      // 足迹视图 / 街道图（OpenFreeMap，WGS-84）/ 离线：原样不改。
      for (final style in [TravelMapStyle.footprint, TravelMapStyle.street, TravelMapStyle.offline]) {
        final c = travelLayerCoord(style, lat, lng);
        expect(c.$1, lat, reason: '${style.name} 必须保持 WGS-84');
        expect(c.$2, lng, reason: '${style.name} 必须保持 WGS-84');
      }
      // 境外坐标在高德图层也原样（wgs84ToGcj02 只对境内纠偏）。
      final tokyo = travelLayerCoord(TravelMapStyle.light, 35.6762, 139.6503);
      expect(tokyo.$1, 35.6762);
      expect(tokyo.$2, 139.6503);
    });

    test('WGS-84 → GCJ-02 纠偏：境内偏移数百米、境外原样不变', () {
      expect(isInChinaBounds(39.9042, 116.4074), isTrue);
      final bj = wgs84ToGcj02(39.9042, 116.4074);
      expect(bj.$1, isNot(closeTo(39.9042, 1e-6)));
      expect(bj.$2, isNot(closeTo(116.4074, 1e-6)));
      expect((bj.$1 - 39.9042).abs(), lessThan(0.02));
      expect((bj.$2 - 116.4074).abs(), lessThan(0.02));
      final tokyo = wgs84ToGcj02(35.6762, 139.6503);
      expect(tokyo.$1, 35.6762);
      expect(tokyo.$2, 139.6503);
      // 往返近似还原。
      final back = gcj02ToWgs84(bj.$1, bj.$2);
      expect(back.$1, closeTo(39.9042, 0.001));
      expect(back.$2, closeTo(116.4074, 0.001));
    });

    test('无坐标城市归入 unlocated，总数不丢；year 缺失的行程不崩', () {
      final marks = buildTravelCityMarks(
        trips: [
          _trip('h1', '杭州', '浙江', '2026-03-12', '2026-03-14'),
          _trip('u1', '火星基地', '浙江', '2026-04-01', '2026-04-02'),
          {'id': 'bad', 'city_name': '', 'province': '', 'start_date': '', 'end_date': ''},
        ],
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
      );
      expect(marks.pins.length, 1);
      expect(marks.pins.single.name, '杭州');
      expect(marks.unlocated.length, 1);
      expect(marks.unlocated.single.name, '火星基地');
      expect(marks.all.length, 2, reason: '无坐标城市仍计入城市总数');
    });
  });
}
