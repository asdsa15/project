// H6 回归：足迹页离线横幅与球面/平面切换（3D）/ 定位 / 图层按钮排布。
// v2.5.13 起 3D 控件升级为页面右上角的球面/平面切换胶囊（travel-sphere-toggle），
// 地图控件行（定位、图层）下移一行避开它；离线时宽屏横幅在左、按钮在右同一行，
// 窄屏按钮一行、横幅自动换到下一行占满整行。全部互不重叠、按钮在屏内，且
// 「重试在线底图」完整落在横幅内、可被真实点中。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/travel_interactive_map.dart';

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

Map<String, dynamic> _trip(String id, String city, String province, String start, String end) => {
      'id': id,
      'city_name': city,
      'province': province,
      'country': '',
      'start_date': start,
      'end_date': end,
      'notes': '',
      'visibility': 'family',
      'photo_urls_json': '[]',
    };

Future<void> _settleTravel(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 140));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 150));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<_FakeAppState> _pumpOffline(WidgetTester tester, Size physicalSize) async {
  tester.view.physicalSize = physicalSize;
  tester.view.devicePixelRatio = 3.0;
  addTearDown(tester.view.reset);
  final state = _FakeAppState([_trip('t1', '成都', '四川', '2026-05-01', '2026-05-05')]);
  addTearDown(state.dispose);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
    home: TravelPage(
      initialSphereMode: false,
      state: state,
      initialStyle: TravelMapStyle.offline,
      disableMapAnimations: true,
      enableTileLayer: false,
    ),
  ));
  await _settleTravel(tester);
  return state;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await rootBundle.loadString('assets/china_provinces.json');
  });

  testWidgets('窄屏 360：离线横幅换到按钮下一行，不遮 3D/定位/图层，重试可点', (tester) async {
    await _pumpOffline(tester, const Size(1080, 1920)); // 360 x 640

    final banner = find.byKey(const ValueKey('travel-offline-banner'));
    final globe = find.byKey(const ValueKey('travel-sphere-toggle'));
    final locate = find.byKey(const ValueKey('travel-locate-all'));
    final style = find.byKey(const ValueKey('travel-map-style'));
    final retry = find.byKey(const ValueKey('travel-map-retry'));
    expect(banner, findsOneWidget);
    expect(globe, findsOneWidget);
    expect(locate, findsOneWidget);
    expect(style, findsOneWidget);
    expect(retry, findsOneWidget);

    final bannerRect = tester.getRect(banner);
    final globeRect = tester.getRect(globe);
    final locateRect = tester.getRect(locate);
    final styleRect = tester.getRect(style);
    expect(bannerRect.overlaps(globeRect), isFalse,
        reason: '窄屏离线横幅不得遮挡 3D 按钮：banner=$bannerRect globe=$globeRect');
    expect(bannerRect.overlaps(locateRect), isFalse);
    expect(bannerRect.overlaps(styleRect), isFalse);
    expect(globeRect.overlaps(locateRect), isFalse);
    expect(globeRect.overlaps(styleRect), isFalse);
    // 3D 切换胶囊在页面右上角；定位、图层同一行靠右，横幅在它们下方独占整行。
    expect(globeRect.right, lessThanOrEqualTo(360 - 12 + 0.5));
    expect(globeRect.left, greaterThanOrEqualTo(0));
    expect((locateRect.top - styleRect.top).abs(), lessThanOrEqualTo(2));
    expect(locateRect.right, lessThanOrEqualTo(styleRect.left));
    expect(styleRect.right, lessThanOrEqualTo(360 - 12 + 0.5));
    expect(locateRect.left, greaterThanOrEqualTo(0));
    expect(bannerRect.top, greaterThanOrEqualTo(globeRect.bottom + 4));
    expect(bannerRect.top, greaterThanOrEqualTo(locateRect.bottom + 4));
    expect(bannerRect.left, greaterThanOrEqualTo(0));
    expect(bannerRect.right, lessThanOrEqualTo(360));
    expect(bannerRect.width, greaterThanOrEqualTo(320));

    // 重试按钮完整落在横幅内，按中心点真实命中后离线横幅消失（未被 3D 按钮拦截）。
    final retryRect = tester.getRect(retry);
    expect(bannerRect.contains(retryRect.center), isTrue);
    expect(retryRect.left, greaterThanOrEqualTo(0));
    expect(retryRect.right, lessThanOrEqualTo(360));
    await tester.tapAt(retryRect.center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsNothing);
    expect(globe, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('极窄屏 320：横幅仍在下一行，重试按钮不被挤出屏幕', (tester) async {
    await _pumpOffline(tester, const Size(960, 1920)); // 320 x 640

    final banner = find.byKey(const ValueKey('travel-offline-banner'));
    final globe = find.byKey(const ValueKey('travel-sphere-toggle'));
    final locate = find.byKey(const ValueKey('travel-locate-all'));
    final style = find.byKey(const ValueKey('travel-map-style'));
    final retry = find.byKey(const ValueKey('travel-map-retry'));
    expect(banner, findsOneWidget);
    expect(globe, findsOneWidget);
    expect(locate, findsOneWidget);
    expect(style, findsOneWidget);
    expect(retry, findsOneWidget);
    final bannerRect = tester.getRect(banner);
    final globeRect = tester.getRect(globe);
    final locateRect = tester.getRect(locate);
    final styleRect = tester.getRect(style);
    final retryRect = tester.getRect(retry);
    expect(bannerRect.overlaps(globeRect), isFalse);
    expect(bannerRect.overlaps(locateRect), isFalse);
    expect(bannerRect.overlaps(styleRect), isFalse);
    expect(globeRect.overlaps(locateRect), isFalse);
    expect(globeRect.overlaps(styleRect), isFalse);
    expect(globeRect.left, greaterThanOrEqualTo(0));
    expect(globeRect.right, lessThanOrEqualTo(320 - 12 + 0.5));
    expect(locateRect.left, greaterThanOrEqualTo(0));
    expect(styleRect.right, lessThanOrEqualTo(320 - 12 + 0.5));
    expect(bannerRect.top, greaterThanOrEqualTo(globeRect.bottom + 4));
    expect(bannerRect.top, greaterThanOrEqualTo(locateRect.bottom + 4));
    expect(bannerRect.left, greaterThanOrEqualTo(0));
    expect(bannerRect.right, lessThanOrEqualTo(320));
    expect(retryRect.left, greaterThanOrEqualTo(0));
    expect(retryRect.right, lessThanOrEqualTo(320));
    expect(bannerRect.contains(retryRect.center), isTrue);

    await tester.tapAt(retryRect.center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsNothing);
    expect(globe, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏 460：离线横幅与定位/图层同一行，3D 切换在其上方，互不重叠', (tester) async {
    await _pumpOffline(tester, const Size(1380, 1920)); // 460 x 640

    final bannerRect =
        tester.getRect(find.byKey(const ValueKey('travel-offline-banner')));
    final globeRect =
        tester.getRect(find.byKey(const ValueKey('travel-sphere-toggle')));
    final locateRect =
        tester.getRect(find.byKey(const ValueKey('travel-locate-all')));
    final styleRect =
        tester.getRect(find.byKey(const ValueKey('travel-map-style')));
    expect(bannerRect.overlaps(globeRect), isFalse);
    expect(bannerRect.overlaps(locateRect), isFalse);
    expect(bannerRect.overlaps(styleRect), isFalse);
    expect(globeRect.overlaps(locateRect), isFalse);
    expect(globeRect.overlaps(styleRect), isFalse);
    expect(bannerRect.right, lessThanOrEqualTo(locateRect.left));
    expect((bannerRect.top - locateRect.top).abs(), lessThanOrEqualTo(2));
    expect(locateRect.right, lessThanOrEqualTo(styleRect.left));
    expect(styleRect.right, lessThanOrEqualTo(460 - 12 + 0.5));
    expect(globeRect.right, lessThanOrEqualTo(460 - 12 + 0.5));
    expect(globeRect.left, greaterThanOrEqualTo(0));
    expect(globeRect.bottom, lessThanOrEqualTo(locateRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('默认足迹图层：无离线横幅，3D 切换在上方、定位/图层同一行靠右', (tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final state = _FakeAppState([_trip('t1', '成都', '四川', '2026-05-01', '2026-05-05')]);
    addTearDown(state.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
      home: TravelPage(
        initialSphereMode: false,
        state: state,
        disableMapAnimations: true,
        enableTileLayer: false,
      ),
    ));
    await _settleTravel(tester);
    final globe = find.byKey(const ValueKey('travel-sphere-toggle'));
    final locate = find.byKey(const ValueKey('travel-locate-all'));
    final style = find.byKey(const ValueKey('travel-map-style'));
    expect(find.byKey(const ValueKey('travel-offline-banner')), findsNothing);
    expect(globe, findsOneWidget);
    expect(locate, findsOneWidget);
    expect(style, findsOneWidget);
    final globeRect = tester.getRect(globe);
    final locateRect = tester.getRect(locate);
    final styleRect = tester.getRect(style);
    expect(globeRect.width, greaterThanOrEqualTo(44));
    expect(globeRect.height, greaterThanOrEqualTo(32));
    expect(globeRect.overlaps(locateRect), isFalse);
    expect(globeRect.overlaps(styleRect), isFalse);
    expect(globeRect.left, greaterThanOrEqualTo(0));
    expect(globeRect.right, lessThanOrEqualTo(360 - 12 + 0.5));
    expect(globeRect.bottom, lessThanOrEqualTo(locateRect.top));
    expect(locateRect.left, greaterThanOrEqualTo(0));
    expect(locateRect.right, lessThanOrEqualTo(styleRect.left));
    expect(styleRect.right, lessThanOrEqualTo(360 - 12 + 0.5));
    expect((locateRect.top - styleRect.top).abs(), lessThanOrEqualTo(2));
    expect(tester.takeException(), isNull);
  });
}
