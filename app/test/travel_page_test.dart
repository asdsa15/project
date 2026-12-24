import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/widgets/trip_editor_sheet.dart';
import 'package:lifeos_app/widgets/trip_memories_sheet.dart';

// 本地内存透明瓦片：v1.8 真地图在测试里绝不联网。
final Uint8List _kTransparentTile = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

class _FakeTileProvider extends TileProvider {
  @override
  ImageProvider getImage(TileCoordinates coordinates, TileLayer options) => MemoryImage(_kTransparentTile);
}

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
  _FakeAppState(
    List<Map<String, dynamic>> tripsInit, {
    List<Map<String, dynamic>> members = const [],
    Map<String, dynamic>? me,
    Map<String, dynamic>? settings,
    List<Map<String, dynamic>> participants = const [],
    List<Map<String, dynamic>> memories = const [],
  }) {
    trips = tripsInit;
    familyMembers = [...members];
    currentMember = me;
    memberSettings = settings;
    tripParticipants = [...participants];
    tripMemories = [...memories];
  }

  final _RecordingClient _client = _RecordingClient();
  final List<Map<String, dynamic>> savedRows = [];
  final List<(String, String)> deletedRows = [];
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

  // v1.7：保存走 upsertLocalResource（乐观本地合并），测试里同步落到内存列表。
  @override
  Future<void> upsertLocalResource(String resource, Map<String, dynamic> row) async {
    final copy = Map<String, dynamic>.from(row);
    switch (resource) {
      case 'trips':
        if (copy['owner_id'] == null && currentMember != null) {
          copy['owner_id'] = currentMember!['id'];
        }
        // 记录的是编辑器提交的原始载荷（新建不带 rev）。
        savedRows.add(Map<String, dynamic>.from(copy));
        // 本地落库语义：新建 rev=1，编辑在原行上合并并把 rev 守恒 +1，
        // 与线上 PUT 后服务端回写的行保持一致（owner_id / rev 不丢）。
        final existing = trips.where((t) => t['id'] == copy['id']).toList();
        final old = existing.isEmpty ? null : existing.first;
        final stored = <String, dynamic>{...(old ?? const <String, dynamic>{}), ...copy};
        stored['rev'] = old == null ? 1 : (((old['rev'] as num?)?.toInt() ?? 0) + 1);
        trips = [stored, ...trips.where((t) => t['id'] != copy['id'])];
        break;
      case 'trip-memories':
        copy.putIfAbsent('owner_id', () => currentMember?['id']);
        tripMemories = [copy, ...tripMemories.where((t) => t['id'] != copy['id'])];
        break;
      case 'trip-participants':
        // 参与者行的主键是 (trip_id, member_id)（与 AppState._rowKeyOf 一致）：按此合并。
        final tid = copy['trip_id'];
        final mid = copy['member_id'];
        final oldIdx = tripParticipants.indexWhere((t) => t['trip_id'] == tid && t['member_id'] == mid);
        final merged = <String, dynamic>{
          if (oldIdx >= 0) ...tripParticipants[oldIdx],
          ...copy,
        };
        tripParticipants = [
          merged,
          ...tripParticipants.where((t) => !(t['trip_id'] == tid && t['member_id'] == mid)),
        ];
        break;
    }
    notifyListeners();
  }

  @override
  Future<void> deleteItem(String resource, String id) async {
    deletedRows.add((resource, id));
    if (resource == 'trip-memories') {
      tripMemories = [
        for (final m in tripMemories)
          if (m['id'] == id) {...m, 'deleted_at': '2026-12-20 00:00:00'} else m,
      ];
    }
    if (resource == 'trip-participants') {
      // id 形如 `tripId|memberId`：普通成员退出同行 = 软删自己的参与者行；派生模型忽略软删行。
      tripParticipants = [
        for (final p in tripParticipants)
          if ('${p['trip_id']}|${p['member_id']}' != id) p,
      ];
    }
    notifyListeners();
  }

  /// 测试里切换当前登录成员（模拟另一位家人登录同一家庭）。
  void switchMe(Map<String, dynamic>? member) {
    currentMember = member;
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
        home: TravelPage(
          initialSphereMode: false,
          state: state,
          tileProvider: _FakeTileProvider(),
          disableMapAnimations: true,
        ),
      );

  // v1.8：三段式抽屉默认收起在 16%，旧用例要断言的统计条/时间轴都在抽屉里，
  // 所以统一先把抽屉展开到全展开（88%）再断言（16→45→88，disableMapAnimations 下瞬时切换）。
  Future<void> expandSheet(WidgetTester tester) async {
    final handle = find.byKey(const ValueKey('travel-sheet-handle'));
    for (var i = 0; i < 2; i++) {
      await tester.tap(handle);
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 50));
  }

  // v1.8：年份从常驻 chips 改为下拉菜单。
  Future<void> openYearMenu(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('travel-year-dropdown')));
    await tester.pumpAndSettle();
  }

  Future<void> closeYearMenu(WidgetTester tester) async {
    Navigator.of(tester.element(find.byType(TravelPage))).pop();
    await tester.pumpAndSettle();
  }

  Future<void> pickYear(WidgetTester tester, String value) async {
    await openYearMenu(tester);
    await tester.tap(find.byKey(ValueKey('travel-year-$value')));
    await tester.pumpAndSettle();
  }

  Future<void> pumpPage(WidgetTester tester, AppState state) async {
    await tester.pumpWidget(wrap(state));
    await tester.pump();
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 400));
    await expandSheet(tester);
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

    // v1.8：空态也显示全屏真地图；但空态不显示 FAB，全页只有一个主操作。
    expect(find.byKey(const ValueKey('travel-map-card')), findsOneWidget);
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
    // v1.7 增加了筛选栏与共同足迹行，三段行程在 800dp 高的默认测试视口里会落到
    // 懒加载缓存区之外；本用例断言整页内容，用高视口一次性渲染。
    tester.view.physicalSize = const Size(1080, 7200);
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

    // v1.9 默认全屏自绘足迹视图（不再默认挂街道瓦片地图）+ 底部抽屉概览。
    expect(find.byKey(const ValueKey('travel-map-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-footprint-stats')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-flutter-map')), findsNothing);
    expect(find.byKey(const ValueKey('travel-sheet')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-sheet-summary-title')), findsOneWidget);
    expect(find.text('点亮 2 省 · 3 城'), findsWidgets);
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

    // v1.7：默认全家视图、年份筛选、统计条下的共同足迹、卡片徽标与回忆入口。
    expect(find.text('全家'), findsOneWidget);
    expect(find.text('我'), findsOneWidget);
    expect(find.text('选成员'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-dropdown')), findsOneWidget);
    expect(find.text('全部年份'), findsOneWidget);
    await openYearMenu(tester);
    expect(find.byKey(const ValueKey('travel-year-all')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2026')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2025')), findsOneWidget);
    await closeYearMenu(tester);
    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    expect(find.descendant(of: shared, matching: find.text('都去过')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('一起去过')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('0 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);
    expect(find.text('家庭可见'), findsNWidgets(3));
    expect(find.text('仅自己'), findsNothing);
    expect(find.text('已发生'), findsNWidgets(3));
    expect(find.text('未标记成员'), findsNWidgets(3));
    expect(find.byKey(const ValueKey('travel-memories-t1')), findsOneWidget);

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
    expect(find.textContaining('点击城市图钉'), findsOneWidget);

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
    // 表单加入省市级联选择器后内容更长；等聚焦备注触发的滚动动画结束再点击，避免 Scrollable 仍在 IgnorePointer。
    await tester.pumpAndSettle();
    expect(find.text('保存足迹'), findsOneWidget);
    expect(find.textContaining('AI'), findsNothing);
    await tester.tap(save);
    await tester.pumpAndSettle();

    // 写入 trips（v1.7：统一走 state.upsertLocalResource）：city_name / province / notes / 照片空数组 / 可见性 / 同行成员。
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
    expect(row['visibility'], 'family');
    expect(row['companion_ids_json'], '[]');
    expect(row.containsKey('rev'), isFalse, reason: '新建不带 rev');
    expect(state.syncCalls, 0, reason: '不再走旧的 syncAll，而是 upsertLocalResource');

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

  // -------------------------------------------------------------------------
  // v1.7 家庭共享 · 分人展示（足迹）
  // -------------------------------------------------------------------------

  Map<String, dynamic> v17Trip(
    String id,
    String owner,
    String city,
    String province,
    String start,
    String end, {
    String visibility = 'family',
    String? title,
    String? companionsJson,
    int? rev,
  }) =>
      {
        'id': id,
        'owner_id': owner,
        'visibility': visibility,
        'city_name': city,
        'province': province,
        'start_date': start,
        'end_date': end,
        'companion_ids_json': ?companionsJson,
        'rev': ?rev,
        'notes': encodeTripNotes(title: title ?? '', notes: ''),
      };

  List<Map<String, dynamic>> twoMemberTrips() => [
        v17Trip('j1', 'jia', '成都', '四川', '2019-05-01', '2019-05-03', title: '成都旧时光'),
        v17Trip('y1', 'yi', '成都', '四川', '2023-08-01', '2023-08-03', title: '成都重逢'),
        v17Trip('c1', 'jia', '乐山', '四川', '2023-10-01', '2023-10-02', title: '乐山同行', companionsJson: '["yi"]'),
        v17Trip('ys', 'yi', '西安', '陕西', '2025-04-01', '2025-04-02', title: '乙的独行', visibility: 'self'),
      ];

  final jiaMember = <String, dynamic>{'id': 'jia', 'name': '甲'};
  final yiMember = <String, dynamic>{'id': 'yi', 'name': '乙'};
  final bingMember = <String, dynamic>{'id': 'bing', 'name': '丙'};

  testWidgets('v1.7 全家：甲乙各自成都→1 城 2 次、都去过成都；含共同行程→一起去过 1；选成员多选与年份筛选', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final trips = twoMemberTrips();
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: jiaMember,
      participants: [
        {'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    // 全家（默认）：self 行程不出现；只有家庭可见行程参与统计。
    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    final stats = find.byKey(const ValueKey('travel-stats'));
    expect(find.text('成都旧时光'), findsOneWidget);
    expect(find.text('成都重逢'), findsOneWidget);
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('乙的独行'), findsNothing);
    // participants 里乙已确认（confirmed、hidden=0）→ 计入同行人并显示真实姓名。
    expect(find.text('同行：乙'), findsOneWidget);
    expect(find.text('已邀请：乙（待确认）'), findsNothing);
    expect(find.text('家庭可见'), findsNWidgets(3));
    expect(find.text('仅自己'), findsNothing);
    expect(find.descendant(of: stats, matching: find.text('2')), findsOneWidget, reason: '2 座城市');
    expect(find.descendant(of: stats, matching: find.text('3')), findsOneWidget, reason: '3 段行程');
    expect(find.descendant(of: stats, matching: find.text('3%')), findsOneWidget, reason: '四川 1/34');
    // 全家统计成员 = 甲乙：都去过 = 成都、乐山（2 城）；一起去过 = 乐山同行（1 次）。
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
    expect(find.textContaining('成都、乐山'), findsOneWidget);
    // 年份选项只来自当前视图可见行程（乙的 2025 self 行程不出现）。
    await openYearMenu(tester);
    expect(find.byKey(const ValueKey('travel-year-2019')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2023')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-year-2025')), findsNothing);
    await closeYearMenu(tester);
    expect(tester.getSize(stats).height, 56);

    // 选成员：弹多选家人，默认勾选当前成员甲；再勾乙 → 确定。
    await tester.tap(find.byKey(const ValueKey('travel-scope-members')));
    await tester.pumpAndSettle();
    expect(find.text('选择成员'), findsOneWidget);
    expect(tester.widget<FilterChip>(find.byKey(const ValueKey('travel-pick-member-jia'))).selected, isTrue);
    expect(tester.widget<FilterChip>(find.byKey(const ValueKey('travel-pick-member-yi'))).selected, isFalse);
    await tester.tap(find.byKey(const ValueKey('travel-pick-member-yi')));
    await tester.pump();
    expect(tester.widget<FilterChip>(find.byKey(const ValueKey('travel-pick-member-yi'))).selected, isTrue);
    await tester.tap(find.byKey(const ValueKey('travel-pick-members-confirm')));
    await tester.pumpAndSettle();

    expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('travel-scope-members'))).selected, isTrue);
    expect(find.text('乙的独行'), findsNothing, reason: '乙的 self 行程对甲不可见');
    expect(find.text('成都旧时光'), findsOneWidget);
    expect(find.text('成都重逢'), findsOneWidget);
    expect(find.text('乐山同行'), findsOneWidget);
    // 甲乙都去过 = 成都、乐山；一起去过 = 乐山同行 1 次。
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
    expect(find.text('点亮 2 省 · 3 城'), findsNothing, reason: '概览标题是 1 省 · 2 城');
    expect(find.text('点亮 1 省 · 2 城'), findsWidgets);

    // 年份筛选 2019：只剩甲的成都旧时光 → 乙 2019 无行程 → 都去过 0 城、一起去过 0 次。
    await pickYear(tester, '2019');
    expect(find.text('成都旧时光'), findsOneWidget);
    expect(find.text('成都重逢'), findsNothing);
    expect(find.text('乐山同行'), findsNothing);
    expect(find.descendant(of: shared, matching: find.text('0 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);

    // 2023：成都重逢 + 乐山同行 → 都去过 = 乐山（1 城）；一起去过 = 1 次。
    await pickYear(tester, '2023');
    expect(find.text('成都旧时光'), findsNothing);
    expect(find.text('成都重逢'), findsOneWidget);
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
    expect(find.textContaining('乐山'), findsWidgets);

    // 全部年份：恢复。
    await pickYear(tester, 'all');
    expect(find.text('成都旧时光'), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);

    // 切到「我」（甲）：只看得到甲参与的行程（j1 成都、c1 乐山），乙自己的 y1 不出现。
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(tester.widget<ChoiceChip>(find.byKey(const ValueKey('travel-scope-mine'))).selected, isTrue);
    expect(find.text('成都旧时光'), findsOneWidget);
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('成都重逢'), findsNothing);
    expect(find.text('乙的独行'), findsNothing);
    expect(find.text('同行：乙'), findsOneWidget);
    // 我的统计：2 座城市（成都、乐山）/ 2 段行程 / 有同行人的 1 次。
    expect(find.descendant(of: stats, matching: find.text('2')), findsNWidgets(2));
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
  });

  testWidgets('v1.7 我视图：乙能看到自己的 self 行程并标「仅自己」；无行程成员看到空态', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final state = _FakeAppState(
      twoMemberTrips(),
      members: [jiaMember, yiMember],
      me: yiMember,
      participants: [
        {'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    // 乙的全家：没有自乙的 self 行程；甲的 j1 也没有乙参与（但家庭可见 → 全家仍展示）。
    expect(find.text('乙的独行'), findsNothing);
    expect(find.text('成都旧时光'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    expect(find.text('乙的独行'), findsOneWidget);
    expect(find.text('成都重逢'), findsOneWidget);
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('成都旧时光'), findsNothing, reason: '甲的 j1 没有乙参与，不在乙的「我」里');
    // ys 是乙自己的 self 行程 → 徽标「仅自己」。
    expect(find.text('仅自己'), findsOneWidget);
    expect(find.text('家庭可见'), findsNWidgets(2));
    // 乙的足迹：3 段行程（成都 ×2 次、西安、乐山）→ 3 座城市；一起去过 = 乐山同行 1 次。
    final stats = find.byKey(const ValueKey('travel-stats'));
    expect(find.descendant(of: stats, matching: find.text('3')), findsNWidgets(2));
    expect(find.descendant(of: shared, matching: find.text('3 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
    // 乙有 2025 的 self 行程年份。
    await openYearMenu(tester);
    expect(find.byKey(const ValueKey('travel-year-2025')), findsOneWidget);
    await closeYearMenu(tester);

    // 丙：没有任何行程 → 「我」空态提示。
    final emptyState = _FakeAppState(
      twoMemberTrips(),
      members: [jiaMember, yiMember, bingMember],
      me: bingMember,
    );
    addTearDown(emptyState.dispose);
    await pumpPage(tester, emptyState);
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('travel-scope-empty')), findsOneWidget);
    expect(find.text('还没有属于你的行程'), findsOneWidget);
    // v1.8：地图常驻；该视图无行程时隐藏 FAB，只在抽屉里显示空态与「记录我的旅程」。
    expect(find.byKey(const ValueKey('travel-map-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-fab')), findsNothing);
    expect(find.text('记录我的旅程'), findsOneWidget);
  });

  testWidgets('v1.7 编辑器新建：shareNewTripsByDefault=false 默认仅自己且不显示同行家人；切家庭可见后多选并写 companion_ids_json', (tester) async {
    final state = _FakeAppState(
      const [],
      members: [jiaMember, yiMember, bingMember],
      me: jiaMember,
      settings: {'home_json': '{"shareNewTripsByDefault":false}'},
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    await tester.tap(find.text('点亮第一座城市'));
    await tester.pumpAndSettle();
    expect(find.byType(TravelEditorPage), findsOneWidget);

    final fam = find.byKey(const ValueKey('travel-editor-visibility-family'));
    final selfChip = find.byKey(const ValueKey('travel-editor-visibility-self'));
    await tester.ensureVisible(fam);
    await tester.pump();
    // memberSettings.home_json.shareNewTripsByDefault=false → 默认仅自己；仅自己时不显示同行家人。
    expect(tester.widget<ChoiceChip>(selfChip).selected, isTrue);
    expect(tester.widget<ChoiceChip>(fam).selected, isFalse);
    expect(find.text('同行家人'), findsNothing);
    expect(find.byKey(const ValueKey('travel-editor-companion-yi')), findsNothing);

    // 切到家庭可见 → 显示同行家人多选（排除 owner 自己）。
    await tester.tap(fam);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(fam).selected, isTrue);
    expect(find.text('同行家人'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-editor-companion-jia')), findsNothing, reason: '排除 owner 自己');
    final yiChip = find.byKey(const ValueKey('travel-editor-companion-yi'));
    await tester.ensureVisible(yiChip);
    await tester.pump();
    await tester.tap(yiChip);
    await tester.pump();
    expect(tester.widget<FilterChip>(yiChip).selected, isTrue);
    expect(find.byKey(const ValueKey('travel-editor-companion-bing')), findsOneWidget);

    // 选城市 + 填标题。
    final search = find.byKey(const ValueKey('travel-editor-search'));
    await tester.ensureVisible(search);
    await tester.pump();
    await tester.enterText(search, '成都');
    await tester.pump();
    final result0 = find.byKey(const ValueKey('travel-editor-result-0'));
    expect(result0, findsOneWidget);
    await tester.ensureVisible(result0);
    await tester.pump();
    await tester.tap(result0);
    await tester.pump();
    final title = find.byKey(const ValueKey('travel-editor-title'));
    await tester.ensureVisible(title);
    await tester.enterText(title, '带乙去成都');
    await tester.pump();

    // 保存。
    final save = find.byKey(const ValueKey('travel-editor-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(state.savedRows.length, 1);
    final row = state.savedRows.single;
    expect(row['visibility'], 'family');
    expect(row['companion_ids_json'], '["yi"]');
    expect(row['city_name'], '成都');
    expect(row['province'], '四川');
    expect(row['owner_id'], 'jia');
    expect(row.containsKey('rev'), isFalse, reason: '新建不带 rev');
    expect(decodeTripNotes(row['notes'].toString()).title, '带乙去成都');
    // 回到页面：新行程出现。v1.7 同行需本人确认：新建时只写了邀请名单，participants
    // 里还没有乙的 confirmed 行 → 乙显示为「已邀请（待确认）」，不算同行人。
    expect(find.byType(TravelEditorPage), findsNothing);
    expect(find.text('带乙去成都'), findsOneWidget);
    expect(find.text('家庭可见'), findsOneWidget);
    expect(find.text('同行：乙'), findsNothing);
    expect(find.text('已邀请：乙（待确认）'), findsOneWidget);
    // 新行程的 owner 是甲 → 甲的「我」里可见。
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(find.text('带乙去成都'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 编辑器新建：没有 home_json 时默认家庭可见；选仅自己保存 → visibility=self、companion_ids_json=[]', (tester) async {
    final state = _FakeAppState(
      const [],
      members: [jiaMember, yiMember],
      me: jiaMember,
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    await tester.tap(find.text('点亮第一座城市'));
    await tester.pumpAndSettle();
    final fam = find.byKey(const ValueKey('travel-editor-visibility-family'));
    final selfChip = find.byKey(const ValueKey('travel-editor-visibility-self'));
    await tester.ensureVisible(fam);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(fam).selected, isTrue, reason: 'shareNewTripsByDefault 缺省 true');
    final yiChip = find.byKey(const ValueKey('travel-editor-companion-yi'));
    expect(yiChip, findsOneWidget);
    await tester.ensureVisible(yiChip);
    await tester.pump();
    await tester.tap(yiChip);
    await tester.pump();
    expect(tester.widget<FilterChip>(yiChip).selected, isTrue);

    // 改选「仅自己」：同行家人区隐藏；即使之前勾过乙，保存时也不再写同行人。
    await tester.tap(selfChip);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(selfChip).selected, isTrue);
    expect(find.text('同行家人'), findsNothing);
    expect(find.byKey(const ValueKey('travel-editor-companion-yi')), findsNothing);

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

    final row = state.savedRows.single;
    expect(row['visibility'], 'self');
    expect(row['companion_ids_json'], '[]');

    // 仅自己的行程：不在全家视图，但在「我」里出现并标「仅自己」。
    // v1.8：地图常驻；全家视图没有可见行程时不渲染该行程的时间轴卡。
    expect(find.byKey(ValueKey('travel-trip-visibility-${row['id']}')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('travel-trip-visibility-${row['id']}')), findsOneWidget);
    expect(find.text('仅自己'), findsOneWidget);
    expect(find.text('家庭可见'), findsNothing);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 编辑已有行程：保存带 rev、保留可见性与同行成员（可改）', (tester) async {
    final trips = [
      v17Trip('t1', 'jia', '成都', '四川', '2026-05-01', '2026-05-05', title: '熊猫基地', companionsJson: '["yi"]', rev: 4),
      v17Trip('ts', 'jia', '西安', '陕西', '2026-04-01', '2026-04-02', title: '独自出差', visibility: 'self', rev: 2),
    ];
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: jiaMember,
      participants: [
        {'trip_id': 't1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final card = find.byKey(const ValueKey('travel-trip-t1'));
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tap(card);
    await tester.pumpAndSettle();
    expect(find.text('编辑足迹'), findsOneWidget);
    final fam = find.byKey(const ValueKey('travel-editor-visibility-family'));
    await tester.ensureVisible(fam);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(fam).selected, isTrue);
    final yiChip = find.byKey(const ValueKey('travel-editor-companion-yi'));
    await tester.ensureVisible(yiChip);
    await tester.pump();
    expect(tester.widget<FilterChip>(yiChip).selected, isTrue, reason: '回填已确认同行人');
    // 取消勾选乙，保存。
    await tester.tap(yiChip);
    await tester.pump();
    final save = find.byKey(const ValueKey('travel-editor-save'));
    await tester.ensureVisible(save);
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();

    final row = state.savedRows.single;
    expect(row['id'], 't1');
    expect(row['rev'], 4, reason: '编辑已有带原 rev');
    expect(row['visibility'], 'family');
    expect(row['companion_ids_json'], '[]');
    expect(decodeTripNotes(row['notes'].toString()).title, '熊猫基地');

    // 打开编辑器前 ensureVisible(card) 把抽屉列表滚到了卡片处，返回后滚动位置保留；
    // v1.8：直接把抽屉内列表的滚动位置归零（不再用 fling 向下拖，否则会把 Drawer 手势收起）。
    final sheetList = tester.widget<ListView>(find.byKey(const ValueKey('travel-sheet-scroll')));
    sheetList.controller!.jumpTo(0);
    await tester.pumpAndSettle();
    // 再编辑「仅自己」的行程：回填 self，保存保留 self 与原 rev。
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    final selfCard = find.byKey(const ValueKey('travel-trip-ts'));
    await tester.ensureVisible(selfCard);
    await tester.pumpAndSettle();
    await tester.tap(selfCard);
    await tester.pumpAndSettle();
    final selfChip = find.byKey(const ValueKey('travel-editor-visibility-self'));
    await tester.ensureVisible(selfChip);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(selfChip).selected, isTrue);
    expect(find.text('同行家人'), findsNothing);
    final save2 = find.byKey(const ValueKey('travel-editor-save'));
    await tester.ensureVisible(save2);
    await tester.pump();
    await tester.tap(save2);
    await tester.pumpAndSettle();
    expect(state.savedRows.length, 2);
    final row2 = state.savedRows.last;
    expect(row2['id'], 'ts');
    expect(row2['rev'], 2);
    expect(row2['visibility'], 'self');
    expect(row2['companion_ids_json'], '[]');

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 旅行回忆：入口打开弹层、按时间倒序、仅本人可删、添加回忆写 trip-memories', (tester) async {
    final memories = [
      {'id': 'mOld', 'trip_id': 't1', 'owner_id': 'jia', 'content': '第一次看熊猫', 'image_url': '', 'created_at': '2026-05-02T10:00:00'},
      {'id': 'mNew', 'trip_id': 't1', 'owner_id': 'yi', 'content': '火锅真香', 'image_url': '', 'created_at': '2026-05-03T10:00:00'},
      {'id': 'mDel', 'trip_id': 't1', 'owner_id': 'jia', 'content': '删掉的回忆', 'image_url': '', 'created_at': '2026-05-04T10:00:00', 'deleted_at': '2026-05-05T10:00:00'},
      {'id': 'mOther', 'trip_id': 't2', 'owner_id': 'jia', 'content': '九寨的水', 'image_url': '', 'created_at': '2026-05-06T10:00:00'},
    ];
    final state = _FakeAppState(
      _sampleTrips(),
      members: [jiaMember, yiMember],
      me: jiaMember,
      memories: memories,
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    // t1 有 2 条有效回忆 → 卡片入口显示数量。
    final entry = find.byKey(const ValueKey('travel-memories-t1'));
    expect(entry, findsOneWidget);
    expect(find.descendant(of: entry, matching: find.text('旅行回忆 2')), findsOneWidget);

    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(TripMemoriesSheet), findsOneWidget);
    expect(find.descendant(of: find.byType(TripMemoriesSheet), matching: find.text('旅行回忆')), findsOneWidget);
    final sheet = find.byType(TripMemoriesSheet);
    expect(find.descendant(of: sheet, matching: find.text('第一次看熊猫')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.text('火锅真香')), findsOneWidget);
    expect(find.text('删掉的回忆'), findsNothing, reason: '软删的回忆不显示');
    expect(find.text('九寨的水'), findsNothing, reason: '别的行程的回忆不显示');

    // 倒序：mNew（05-03）在 mOld（05-02）之上。
    final newCard = find.byKey(const ValueKey('travel-memory-mNew'));
    final oldCard = find.byKey(const ValueKey('travel-memory-mOld'));
    expect(newCard, findsOneWidget);
    expect(oldCard, findsOneWidget);
    expect(tester.getTopLeft(newCard).dy, lessThan(tester.getTopLeft(oldCard).dy));
    // 仅自己的回忆有删除按钮：mOld 是甲的 → 有；mNew 是乙的 → 无。
    expect(find.byKey(const ValueKey('travel-memory-delete-mOld')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-memory-delete-mNew')), findsNothing);

    // 添加回忆：文字必填。
    await tester.tap(find.byKey(const ValueKey('travel-memory-save')));
    await tester.pump();
    expect(state.tripMemories.length, memories.length, reason: '空内容不写入');

    await tester.enterText(find.byKey(const ValueKey('travel-memory-input')), '和爸爸一起吃了火锅');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('travel-memory-save')));
    await tester.pumpAndSettle();

    expect(state.tripMemories.length, memories.length + 1);
    final added = state.tripMemories.firstWhere((m) => m['content'] == '和爸爸一起吃了火锅');
    expect(added['trip_id'], 't1');
    expect(added['owner_id'], 'jia');
    expect((added['id'] ?? '').toString(), isNotEmpty);
    expect((added['created_at'] ?? '').toString(), isNotEmpty);
    final addedId = added['id'].toString();
    expect(find.text('和爸爸一起吃了火锅'), findsOneWidget);
    // 新回忆在列表最上方（created_at 最新）。
    expect(tester.getTopLeft(find.byKey(ValueKey('travel-memory-$addedId'))).dy,
        lessThan(tester.getTopLeft(newCard).dy));

    // 关闭弹层：卡片入口计数更新为 3。
    await tester.tap(find.byKey(const ValueKey('travel-memories-close')));
    await tester.pumpAndSettle();
    expect(find.byType(TripMemoriesSheet), findsNothing);
    expect(find.descendant(of: entry, matching: find.text('旅行回忆 3')), findsOneWidget);

    // 重新打开并删除自己的回忆。
    await tester.ensureVisible(entry);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final delBtn = find.byKey(ValueKey('travel-memory-delete-$addedId'));
    expect(delBtn, findsOneWidget);
    await tester.tap(delBtn);
    await tester.pumpAndSettle();
    expect(find.text('删除这段回忆？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('travel-memory-delete-confirm')));
    await tester.pumpAndSettle();
    expect(state.deletedRows, contains(('trip-memories', addedId)));
    expect(find.byKey(ValueKey('travel-memory-$addedId')), findsNothing);
    expect(find.text('和爸爸一起吃了火锅'), findsNothing);
    // 别人的回忆仍在，且仍不可删。
    expect(find.byKey(const ValueKey('travel-memory-mNew')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-memory-delete-mNew')), findsNothing);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 同行确认：乙从「已邀请待确认」到确认参加后才计入同行；隐藏名字只影响名单不丢统计', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final trips = twoMemberTrips();
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: yiMember,
      participants: const [],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    // 乙收到甲的邀请：邀请卡 + 卡片上的待确认提示；participants 尚无行 → 乙还不算同行人。
    expect(find.byKey(const ValueKey('travel-invite-c1')), findsOneWidget);
    expect(find.text('甲 邀请你确认一起参加这段行程'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-trip-pending-c1')), findsOneWidget);
    expect(find.text('已邀请：乙（待确认）'), findsOneWidget);
    expect(find.text('同行：乙'), findsNothing);
    // 全家：都去过 = 成都（甲 j1、乙 y1），一起去过 = 0（邀请未确认不算）。
    expect(find.descendant(of: shared, matching: find.text('1 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);

    // 确认参加：写入自己的参与者行 status=confirmed，邀请卡消失，乙成为同行人。
    await tester.tap(find.byKey(const ValueKey('travel-invite-accept-c1')));
    await tester.pumpAndSettle();
    final confirmed = state.tripParticipants
        .where((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi')
        .toList();
    expect(confirmed, hasLength(1));
    expect(confirmed.single['status'], 'confirmed');
    expect(find.byKey(const ValueKey('travel-invite-c1')), findsNothing, reason: '回应后邀请卡消失');
    expect(find.byKey(const ValueKey('travel-trip-pending-c1')), findsNothing);
    expect(find.text('同行：乙'), findsOneWidget);
    // 确认后乙也去过乐山（c1）：甲 {成都, 乐山}、乙 {成都, 乐山, 西安} → 都去过 2 城。
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget, reason: '确认后才算「一起去过」');

    // 隐藏我的名字：只影响同行名单里的显示名，统计仍计入。
    final hideChip = find.byKey(const ValueKey('travel-trip-hide-me-c1'));
    expect(hideChip, findsOneWidget);
    await tester.tap(hideChip);
    await tester.pumpAndSettle();
    expect(
      state.tripParticipants.firstWhere((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi')['hidden'],
      1,
    );
    expect(find.text('同行：乙'), findsNothing, reason: '隐藏后不再报自己的名字');
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget, reason: 'hidden 仍计入一起去过');
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);

    // 再点一次取消隐藏：名字恢复显示，hidden=0。
    await tester.tap(hideChip);
    await tester.pumpAndSettle();
    expect(
      state.tripParticipants.firstWhere((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi')['hidden'],
      0,
    );
    expect(find.text('同行：乙'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 邀请不接受：不计同行；立即在编辑器「同行确认」里重新加入', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final trips = twoMemberTrips();
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: yiMember,
      participants: [
        {'trip_id': 'c1', 'member_id': 'yi', 'status': 'offered', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    expect(find.byKey(const ValueKey('travel-invite-c1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('travel-invite-decline-c1')));
    await tester.pumpAndSettle();
    expect(
      state.tripParticipants.firstWhere((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi')['status'],
      'declined',
    );
    expect(find.byKey(const ValueKey('travel-invite-c1')), findsNothing);
    expect(find.byKey(const ValueKey('travel-trip-pending-c1')), findsNothing);
    expect(find.text('同行：乙'), findsNothing);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 城')), findsOneWidget);

    // 打开 c1 的编辑器：能看到「同行确认」区，状态 declined → 提供「重新加入同行」。
    await tester.tap(find.text('乐山同行'));
    await tester.pumpAndSettle();
    expect(find.byType(TravelEditorPage), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-editor-participation-hint')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-editor-decline')), findsNothing);
    expect(find.byKey(const ValueKey('travel-editor-rejoin')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('travel-editor-rejoin')));
    await tester.pumpAndSettle();
    expect(
      state.tripParticipants.firstWhere((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi')['status'],
      'confirmed',
    );
    // 重新加入后：出现「隐藏我的名字」与「退出这次同行」，不再是已退出提示。
    expect(find.byKey(const ValueKey('travel-editor-rejoin')), findsNothing);
    expect(find.byKey(const ValueKey('travel-editor-hide-me')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-editor-leave')), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 行程 owner 退出同行：行程保留且仍计入本人城市，不再算「一起去过」；可重新加入', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final trips = twoMemberTrips();
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: jiaMember,
      participants: [
        {'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('同行：乙'), findsOneWidget);
    // 甲 {成都, 乐山}、乙 {成都, 乐山, 西安}（ys 是乙的 self，对甲不可见但计入乙自己的城市）→ 都去过 2 城。
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget, reason: '都去过成都、乐山');
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);

    final leaveBtn = find.byKey(const ValueKey('travel-trip-leave-c1'));
    expect(leaveBtn, findsOneWidget);
    await tester.tap(leaveBtn);
    await tester.pumpAndSettle();
    final ownerRow = state.tripParticipants
        .where((p) => p['trip_id'] == 'c1' && p['member_id'] == 'jia')
        .toList();
    expect(ownerRow, hasLength(1));
    expect(ownerRow.single['status'], 'declined', reason: 'owner 退同行写 declined，不删行程');
    expect(state.deletedRows.where((r) => r.$1 == 'trip-participants'), isEmpty);
    // 行程保留在我（甲）的足迹里。
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-trip-rejoin-c1')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-trip-leave-c1')), findsNothing);
    // 甲仍去过成都/乐山（行程保留），乙去过成都/乐山/西安 → 都去过仍是 2 城；
    // 但 c1 的确认同行人只剩乙一人 → 一起去过 0 次。
    expect(find.descendant(of: shared, matching: find.text('2 城')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);
    expect(find.text('同行：乙'), findsOneWidget, reason: '乙仍是同行人，只是不再算上甲');

    // 切到「我」：行程还在（owner 仍归属），2 城。
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('成都旧时光'), findsOneWidget);

    // 重新加入同行：恢复 confirmed，一起去过回到 1 次。
    await tester.tap(find.byKey(const ValueKey('travel-trip-rejoin-c1')));
    await tester.pumpAndSettle();
    expect(
      state.tripParticipants.firstWhere((p) => p['trip_id'] == 'c1' && p['member_id'] == 'jia')['status'],
      'confirmed',
    );
    expect(find.byKey(const ValueKey('travel-trip-rejoin-c1')), findsNothing);
    expect(find.byKey(const ValueKey('travel-trip-leave-c1')), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('v1.7 普通同行人退出这次同行：软删自己的参与者行，行程保留但不再计入我的足迹', (tester) async {
    tester.view.physicalSize = const Size(1080, 7200);
    final trips = twoMemberTrips();
    final state = _FakeAppState(
      trips,
      members: [jiaMember, yiMember],
      me: yiMember,
      participants: [
        {'trip_id': 'c1', 'member_id': 'yi', 'status': 'confirmed', 'hidden': 0},
      ],
    );
    addTearDown(state.dispose);
    await pumpPage(tester, state);

    final shared = find.byKey(const ValueKey('travel-shared-stats'));
    expect(find.text('同行：乙'), findsOneWidget);
    expect(find.descendant(of: shared, matching: find.text('1 次')), findsOneWidget);
    expect(find.byKey(const ValueKey('travel-trip-hide-me-c1')), findsOneWidget, reason: '乙不是 owner，可隐藏名字');

    await tester.tap(find.byKey(const ValueKey('travel-trip-leave-c1')));
    await tester.pumpAndSettle();
    expect(state.deletedRows, contains(('trip-participants', 'c1|yi')));
    expect(
      state.tripParticipants.where((p) => p['trip_id'] == 'c1' && p['member_id'] == 'yi'),
      isEmpty,
    );
    // 全家视图里行程还在（甲的家庭行程），但乙不再是同行人，也不算「一起去过」。
    expect(find.text('乐山同行'), findsOneWidget);
    expect(find.text('同行：乙'), findsNothing);
    expect(find.byKey(const ValueKey('travel-trip-leave-c1')), findsNothing);
    expect(find.descendant(of: shared, matching: find.text('0 次')), findsOneWidget);
    // 我（乙）：只有自己的 y1，c1 已不在我的足迹里。
    await tester.tap(find.byKey(const ValueKey('travel-scope-mine')));
    await tester.pumpAndSettle();
    expect(find.text('成都重逢'), findsOneWidget);
    expect(find.text('乐山同行'), findsNothing);

    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });
}
