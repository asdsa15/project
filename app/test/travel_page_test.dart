import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/trip_editor_sheet.dart';
import 'package:lifeos_app/widgets/travel_map_view.dart';

// 假 API 客户端：记录 upsert，不发任何网络请求。
class _RecordingClient extends LifeOsApiClient {
  _RecordingClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: '');

  final List<(String, Map<String, dynamic>)> upserts = [];

  @override
  Future<Map<String, dynamic>> upsertResource(String resource, Map<String, dynamic> row) async {
    final copy = Map<String, dynamic>.from(row);
    upserts.add((resource, copy));
    return {'ok': true, ...copy};
  }
}

// 假 AppState：只提供内存中的 trips，屏蔽网络同步；syncAll 时把刚 upsert 的
// trips 行并回本地列表（模拟服务端回读），并通知页面刷新。
class _FakeAppState extends AppState {
  _FakeAppState(List<Map<String, dynamic>> tripsInit) {
    trips = tripsInit;
  }

  final _RecordingClient _client = _RecordingClient();
  final List<Map<String, dynamic>> savedRows = [];
  int syncCalls = 0;

  @override
  LifeOsApiClient get client => _client;

  @override
  Future<void> syncAll() async {
    syncCalls++;
    for (final u in _client.upserts) {
      if (u.$1 != 'trips') continue;
      final row = u.$2;
      savedRows.add(row);
      trips = [row, ...trips.where((t) => t['id'] != row['id'])];
    }
    _client.upserts.clear();
    notifyListeners();
  }
}

List<Map<String, dynamic>> _sampleTrips() => [
      {
        'id': 't1',
        'city_name': '成都',
        'province': '四川',
        'start_date': '2026-05-01',
        'end_date': '2026-05-05',
        'notes': encodeTripNotes(title: '熊猫基地', companions: '妈妈、阿哲', notes: '看了花花，吃了火锅。'),
      },
      {
        'id': 't2',
        'city_name': '阿坝',
        'province': '四川',
        'start_date': '2025-10-02',
        'end_date': '2025-10-04',
        'notes': encodeTripNotes(title: '九寨沟', notes: ''),
      },
      {
        'id': 't3',
        'city_name': '杭州',
        'province': '浙江',
        'start_date': '2026-03-12',
        'end_date': '2026-03-14',
        'notes': encodeTripNotes(title: '西湖', notes: ''),
      },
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

  Widget wrap(AppState state) => MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: TravelPage(state: state),
      );

  Future<void> pumpPage(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(wrap(state));
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('空态：统计条为 0、只有主按钮「点亮第一座城市」，不显示 FAB 与地图卡', (tester) async {
    final state = _FakeAppState(const []);
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    expect(find.text('足迹'), findsOneWidget);
    final stats = find.byKey(const ValueKey('travel-stats'));
    expect(stats, findsOneWidget);
    expect(tester.getSize(stats).height, 56);
    expect(find.descendant(of: stats, matching: find.text('点亮省份')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('/34')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('0%')), findsOneWidget);

    expect(find.byKey(const ValueKey('travel-empty')), findsOneWidget);
    expect(find.text('还没有点亮任何城市'), findsOneWidget);
    expect(find.text('点亮第一座城市'), findsOneWidget);

    // 空态不显示地图卡，也不显示 FAB：全页只有一个主操作。
    expect(find.byKey(const ValueKey('travel-map-card')), findsNothing);
    expect(find.byKey(const ValueKey('travel-fab')), findsNothing);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.text('点亮城市'), findsNothing);
  });

  testWidgets('空态主按钮打开全屏编辑器，保存按钮为「保存足迹」', (tester) async {
    final state = _FakeAppState(const []);
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    await tester.tap(find.text('点亮第一座城市'));
    await tester.pumpAndSettle();

    expect(find.byType(TravelEditorPage), findsOneWidget);
    expect(find.text('保存足迹'), findsOneWidget);
    // 旧入口已移除。
    expect(find.text('地图选点'), findsNothing);
    expect(find.text('选择省份'), findsNothing);
    expect(find.text('AI 识别'), findsNothing);
    // 搜索框占位。
    expect(find.textContaining('搜索城市'), findsWidgets);
  });

  testWidgets('有记录：统计条、地图卡、按年分组时间轴与唯一 FAB', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final stats = find.byKey(const ValueKey('travel-stats'));
    expect(tester.getSize(stats).height, 56);
    // 2 个省份 / 3 座城市 / 3 段行程，2/34 → 6%。
    expect(find.descendant(of: stats, matching: find.text('2')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('/34')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('3')), findsNWidgets(2));
    expect(find.descendant(of: stats, matching: find.text('6%')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('点亮省份')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('城市')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('行程')), findsOneWidget);

    // 地图卡（只做展示 + 点击已点亮城市弹 sheet）。
    expect(find.byKey(const ValueKey('travel-map-card')), findsOneWidget);
    expect(find.byType(TravelMapCard), findsOneWidget);
    expect(find.text('足迹地图'), findsOneWidget);
    expect(find.text('2 省 · 3 城'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-map-help')), findsOneWidget);
    // 旧图例说明不再出现。
    expect(find.text('双指缩放 / 拖动平移'), findsNothing);

    // 空态引导消失。
    expect(find.byKey(const ValueKey('travel-empty')), findsNothing);
    expect(find.text('点亮第一座城市'), findsNothing);

    // 按年分组：2026 年在上（2 段），2025 年在下（1 段）。
    expect(find.text('2026 年'), findsOneWidget);
    expect(find.text('2025 年'), findsOneWidget);
    expect(find.text('2 段行程'), findsOneWidget);
    expect(find.text('1 段行程'), findsOneWidget);
    expect(tester.getTopLeft(find.text('2026 年')).dy, lessThan(tester.getTopLeft(find.text('2025 年')).dy));

    // 行程卡内容：标题 / 日期 / 同行人 / 备注。
    expect(find.text('熊猫基地'), findsOneWidget);
    expect(find.text('西湖'), findsOneWidget);
    expect(find.text('九寨沟'), findsOneWidget);
    expect(find.textContaining('2026-05-01 – 05-05'), findsOneWidget);
    expect(find.text('同行：妈妈、阿哲'), findsOneWidget);
    expect(find.text('看了花花，吃了火锅。'), findsOneWidget);

    // 唯一 FAB。
    expect(find.byType(FloatingActionButton), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-fab')), findsOneWidget);
    expect(find.text('点亮城市'), findsOneWidget);
  });

  testWidgets('地图卡 ? 帮助按钮打开操作说明，图下方不再常驻缩放/拖动说明', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    // 默认视图没有常驻的操作图例。
    expect(find.text('地图怎么看'), findsNothing);
    expect(find.textContaining('双指缩放、拖动平移'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('travel-map-help')));
    await tester.pumpAndSettle();

    expect(find.text('地图怎么看'), findsOneWidget);
    expect(find.textContaining('双指缩放、拖动平移'), findsOneWidget);
    expect(find.textContaining('点击金色城市'), findsOneWidget);

    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    expect(find.text('地图怎么看'), findsNothing);
  });

  testWidgets('唯一 FAB「点亮城市」打开全屏编辑器', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    await tester.tap(find.byKey(const ValueKey('travel-fab')));
    await tester.pumpAndSettle();

    expect(find.byType(TravelEditorPage), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.text('保存足迹'), findsOneWidget);
    expect(find.text('地图选点'), findsNothing);
    expect(find.text('选择省份'), findsNothing);
  });

  testWidgets('点击时间轴行程卡沿用编辑器并回填原有内容', (tester) async {
    final state = _FakeAppState(_sampleTrips());
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final card = find.byKey(const ValueKey('travel-trip-t1'));
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tap(card);
    await tester.pumpAndSettle();

    expect(find.byType(TravelEditorPage), findsOneWidget);
    expect(find.text('编辑足迹'), findsOneWidget);
    expect(find.text('保存足迹'), findsOneWidget);

    // 标题回填到输入框。
    final title = find.byKey(const ValueKey('travel-editor-title'));
    expect(tester.widget<TextField>(title).controller!.text, '熊猫基地');

    // 城市只读回填（必填字段不可手输）。
    final city = find.byKey(const ValueKey('travel-editor-city'));
    await tester.ensureVisible(city);
    await tester.pump();
    expect(find.descendant(of: city, matching: find.text('成都 · 四川')), findsOneWidget);
    expect(find.descendant(of: city, matching: find.byType(TextField)), findsNothing);

    // 同行人与备注回填。
    final companions = find.byKey(const ValueKey('travel-editor-companions'));
    await tester.ensureVisible(companions);
    await tester.pump();
    expect(tester.widget<TextField>(companions).controller!.text, '妈妈、阿哲');

    final notes = find.byKey(const ValueKey('travel-editor-notes'));
    await tester.ensureVisible(notes);
    await tester.pump();
    expect(tester.widget<TextField>(notes).controller!.text, '看了花花，吃了火锅。');

    // 照片区为空时是 3 个占位 tile，首格是「添加照片」。
    final addPhoto = find.byKey(const ValueKey('travel-editor-add-photo'));
    await tester.ensureVisible(addPhoto);
    await tester.pump();
    expect(find.text('添加照片'), findsOneWidget);
  });

  testWidgets('搜索城市→选城市→填标题→保存足迹：写回 trips 并刷新时间轴', (tester) async {
    final state = _FakeAppState(const []);
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    await tester.tap(find.text('点亮第一座城市'));
    await tester.pumpAndSettle();
    expect(find.byType(TravelEditorPage), findsOneWidget);

    // ① 搜索城市：输入后本地候选立即出现，点选第一条（不必等防抖网络请求）。
    final search = find.byKey(const ValueKey('travel-editor-search'));
    await tester.enterText(search, '成都');
    await tester.pump();
    final result0 = find.byKey(const ValueKey('travel-editor-result-0'));
    expect(result0, findsOneWidget);
    await tester.ensureVisible(result0);
    await tester.pump();
    await tester.tap(result0);
    await tester.pump();

    // ② 选城市：只读的「城市（必填）」回填为「成都 · 四川」。
    final city = find.byKey(const ValueKey('travel-editor-city'));
    expect(find.descendant(of: city, matching: find.text('成都 · 四川')), findsOneWidget);

    // ③ 行程标题（可选）。
    final title = find.byKey(const ValueKey('travel-editor-title'));
    await tester.ensureVisible(title);
    await tester.enterText(title, '成都周末');
    await tester.pump();

    // 起止日期字段已带默认值（出发日期必填、返程可选）。
    expect(find.byKey(const ValueKey('travel-editor-start-date')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-editor-end-date')), findsOneWidget);

    // 同行人 / 备注（可选）。
    final companions = find.byKey(const ValueKey('travel-editor-companions'));
    await tester.ensureVisible(companions);
    await tester.enterText(companions, '小满');
    await tester.pump();
    final notes = find.byKey(const ValueKey('travel-editor-notes'));
    await tester.ensureVisible(notes);
    await tester.enterText(notes, '人民公园喝茶');
    await tester.pump();

    // ④ 保存足迹：唯一主按钮，无 AI 星标。
    final save = find.byKey(const ValueKey('travel-editor-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    expect(find.text('保存足迹'), findsOneWidget);
    expect(find.textContaining('AI'), findsNothing);
    await tester.tap(save);
    await tester.pumpAndSettle();

    // 写入 trips：city_name / province / notes（标题+同行人+备注）/ 照片空数组。
    expect(state.savedRows.length, 1);
    final row = state.savedRows.single;
    expect(row['id'], isNotNull);
    expect(row['city_name'], '成都');
    expect(row['province'], '四川');
    expect(row['start_date'], isNotEmpty);
    final meta = decodeTripNotes(row['notes'].toString());
    expect(meta.title, '成都周末');
    expect(meta.companions, '小满');
    expect(meta.notes, '人民公园喝茶');
    expect(row['photo_urls_json'], '[]');
    expect(state.syncCalls, 1);

    // 保存后回到足迹页：空态消失，地图卡 + 时间轴出现，FAB 出现且唯一。
    expect(find.byType(TravelEditorPage), findsNothing);
    expect(find.byKey(const ValueKey('travel-empty')), findsNothing);
    expect(find.byKey(const ValueKey('travel-map-card')), findsOneWidget);
    expect(find.text('成都周末'), findsOneWidget);
    expect(find.text('同行：小满'), findsOneWidget);
    expect(find.text('人民公园喝茶'), findsOneWidget);
    expect(find.text('1 段行程'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);
    final stats = find.byKey(const ValueKey('travel-stats'));
    expect(find.descendant(of: stats, matching: find.text('/34')), findsOneWidget);
    expect(find.descendant(of: stats, matching: find.text('3%')), findsOneWidget);

    // 让保存成功的 SnackBar 计时器走完，避免残留 Timer。
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });
}
