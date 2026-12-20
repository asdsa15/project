import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/widgets/travel_map_view.dart';

/// 与 travel_map_view.dart 主图保持一致的正投影参数（用于算出「四川」标注点的大致屏幕位置）。
Offset _projectForTest(Offset lonLat, Size size) {
  const minLon = 73.2, maxLon = 135.5, minLat = 17.55, maxLat = 53.9, lonK = 0.82, pad = 4.0;
  final w = size.width - pad * 2;
  final h = size.height - pad * 2;
  final k = w / ((maxLon - minLon) * lonK) < h / (maxLat - minLat)
      ? w / ((maxLon - minLon) * lonK)
      : h / (maxLat - minLat);
  final mapW = (maxLon - minLon) * lonK * k;
  final mapH = (maxLat - minLat) * k;
  final left = (size.width - mapW) / 2;
  final top = (size.height - mapH) / 2;
  return Offset(left + (lonLat.dx - minLon) * lonK * k, top + (maxLat - lonLat.dy) * k);
}

void main() {
  // 地图资产在 testWidgets 的 FakeAsync 区域里加载会挂起，先在真实事件循环里预热
  // rootBundle 的字符串缓存，之后组件里的 rootBundle.loadString 会同步命中缓存。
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

    Widget wrap(Widget child) => MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: Scaffold(body: child),
      );

    // 首页底图是异步资产；testWidgets 的 FakeAsync 不推进真实 IO，
    // 需用 runAsync 让加载完成，再 pump 触发 setState。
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

  testWidgets('空态：标题、地图与引导按钮齐全，点按钮触发新增', (tester) async {
    var added = 0;
    await pumpMap(tester, TravelMapView(
      trips: const [],
      onTapProvince: (_) {},
      onDeleteTrip: (_) {},
      onAddTrip: () => added++,
    ));

    expect(find.text('家庭足迹地图'), findsOneWidget);
    expect(find.text('还没点亮第一座城市'), findsOneWidget);
    expect(find.text('点亮第一座城市'), findsOneWidget);
    expect(find.text('足迹记录'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('点亮第一座城市'));
    await tester.pump();
    expect(added, 1);
  });

  testWidgets('有记录：统计、城市卡片、按年分组、地图点击省份回调', (tester) async {
    String? tapped;
    String? deleted;
    Map<String, dynamic>? edited;
    final trips = <Map<String, dynamic>>[
      {'id': 't1', 'province': '四川', 'city_name': '成都', 'start_date': '2026-05-01', 'end_date': '2026-05-05', 'notes': '熊猫基地', 'lat': 30.66, 'lng': 104.06},
      {'id': 't2', 'province': '四川', 'city_name': '成都', 'start_date': '2025-10-01', 'end_date': '', 'notes': '', 'lat': 30.66, 'lng': 104.06},
      {'id': 't3', 'province': '浙江', 'city_name': '杭州', 'start_date': '2026-08-01', 'end_date': '', 'notes': '西湖', 'lat': 30.25, 'lng': 120.16},
      {'id': 't4', 'province': '', 'city_name': '阿坝', 'start_date': '2026-09-01', 'end_date': '2026-09-02', 'notes': '', 'lat': null, 'lng': null},
    ];
    await pumpMap(tester, TravelMapView(
      trips: trips,
      onTapProvince: (p) => tapped = p,
      onDeleteTrip: (id) => deleted = id,
      onEditTrip: (t) => edited = t,
      onAddTrip: () {},
    ));

    // 顶部统计：2 个省（四川/浙江，阿坝通过行政区划树反查到四川）、3 座城市、4 段旅程、6%
    expect(find.text('已点亮 2/34 省 · 3 座城市'), findsOneWidget);
    expect(find.text('6%'), findsOneWidget);
    // 年度分组与卡片（按年份倒序：2026 在前、2025 在后）
    expect(find.text('2026 年'), findsOneWidget);
    expect(find.text('2025 年'), findsOneWidget);
    expect(find.text('3 段旅程'), findsOneWidget);
    expect(find.text('1 段旅程'), findsOneWidget);
    expect(find.text('成都'), findsNWidgets(2));
    expect(find.text('杭州'), findsOneWidget);
    expect(find.text('阿坝'), findsOneWidget);
    expect(find.text('2026-05-01 – 05-05'), findsOneWidget);
    expect(find.text('熊猫基地'), findsOneWidget);
    expect(find.text('日期未填'), findsNothing);
    expect(tester.takeException(), isNull);

    // 地图点击：在 CustomPaint 上按「四川」标注经纬度位置点一下，应回调「四川」
    final map = find.byWidgetPredicate((w) => w is CustomPaint && w.painter.runtimeType.toString() == '_ChinaMapPainter');
    expect(map, findsOneWidget);
    final box = tester.getRect(map);
    final local = _projectForTest(const Offset(102.693, 30.675), box.size);
    await tester.tapAt(box.topLeft + local);
    await tester.pump();
    expect(tapped, '四川');

    // 卡片编辑与删除入口
    await tester.tap(find.byTooltip('编辑').first);
    await tester.pump();
    expect(edited?['id'], isNotNull);
    await tester.tap(find.byTooltip('删除').first);
    await tester.pumpAndSettle();
    expect(find.text('删除这条足迹？'), findsOneWidget);
    await tester.tap(find.text('删除').last);
    await tester.pumpAndSettle();
    expect(deleted, edited?['id']);
    expect(find.textContaining('已删除'), findsOneWidget);
  });

  testWidgets('全屏地图可打开并展示统计', (tester) async {
    await pumpMap(tester, TravelMapView(
      trips: [
        {'id': 't1', 'province': '四川', 'city_name': '成都', 'start_date': '2026-05-01', 'end_date': '', 'notes': ''},
      ],
      onTapProvince: (_) {},
      onDeleteTrip: (_) {},
      onAddTrip: () {},
    ));
    await tester.tap(find.byTooltip('全屏看地图'));
    await tester.pumpAndSettle();
    expect(find.text('已点亮 1 / 34 个省级单位 · 3%'), findsOneWidget);
    expect(find.text('点任意省份即可返回并点亮一座城'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('家庭足迹地图'), findsOneWidget);
  });

  testWidgets('小屏（320dp 宽）不溢出', (tester) async {
    final view = tester.view;
    view.physicalSize = const Size(960, 1920);
    view.devicePixelRatio = 3.0;
    await pumpMap(tester, TravelMapView(
      trips: [
        {'id': 't1', 'province': '四川', 'city_name': '成都', 'start_date': '2026-05-01', 'end_date': '', 'notes': '很长的一段备注' * 3},
      ],
      onTapProvince: (_) {},
      onDeleteTrip: (_) {},
      onAddTrip: () {},
    ));
    expect(tester.takeException(), isNull);
    expect(find.text('家庭足迹地图'), findsOneWidget);
  });
}
