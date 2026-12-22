// 足迹 v2.3（方案 §10.5 F1–F5）自动化验收：
// F1 省→市下钻与数据来源 / 估算标注；F2 时间轴 ↔ 地图镜头联动、缺照片占位；
// F3 家庭统计去重（同行不重复累计）；F4 年度短片模型 / 导出 / 清理临时文件；
// F5 3D 正交地球投影 / 夹取 / 弧线 / 降级与页面开关。
import 'dart:convert';
import 'dart:io';

import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/travel_annual_review_page.dart';
import 'package:lifeos_app/pages/travel_page.dart';
import 'package:lifeos_app/services/annual_film_exporter.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/travel_family_stats.dart';
import 'package:lifeos_app/utils/travel_film.dart';
import 'package:lifeos_app/utils/travel_stats.dart';
import 'package:lifeos_app/widgets/travel_city_marks.dart';
import 'package:lifeos_app/widgets/travel_footprint_view.dart';
import 'package:lifeos_app/widgets/travel_globe_view.dart';

class _SilentClient extends LifeOsApiClient {
  _SilentClient() : super(baseUrl: 'http://127.0.0.1:9', apiKey: '');
}

class _FakeAppState extends AppState {
  _FakeAppState(
    List<Map<String, dynamic>> tripsInit, {
    List<Map<String, dynamic>> memories = const [],
    List<Map<String, dynamic>> members = const [],
    Map<String, dynamic>? me,
    List<Map<String, dynamic>> participants = const [],
  }) {
    trips = tripsInit;
    tripMemories = [...memories];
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

/// 测试用导出器：同步写作业目录（避免在 testWidgets FakeAsync 里等真实 IO）。
class _FakeFilmExporter implements AnnualFilmExporter {
  _FakeFilmExporter(this.root);

  final Directory root;
  int jobs = 0;

  @override
  String get id => 'fake_exporter';

  @override
  String get label => '分镜帧序列';

  @override
  String get formatLabel => '分镜帧序列（PNG）+ storyboard.json（非 MP4，测试替身）';

  @override
  bool get producesVideo => false;

  @override
  Future<AnnualFilmExportResult> export(
    AnnualFilm film, {
    AnnualFilmQuality? quality,
    Directory? rootDir,
    AnnualFilmFrameRenderer? renderer,
    String? jobName,
  }) async {
    jobs++;
    final dir = Directory('${(rootDir ?? root).path}${Platform.pathSeparator}${kAnnualFilmTempPrefix}fake_$jobs')
      ..createSync(recursive: true);
    final frames = <String>[];
    for (var i = 0; i < film.slides.length; i++) {
      final f = File('${dir.path}${Platform.pathSeparator}frame_$i.png')..writeAsStringSync('png$i');
      frames.add(f.path);
    }
    final manifest = File('${dir.path}${Platform.pathSeparator}storyboard.json')..writeAsStringSync('{"video":false}');
    return AnnualFilmExportResult(
      jobDir: dir.path,
      framePaths: frames,
      manifestPath: manifest.path,
      formatLabel: formatLabel,
      producesVideo: false,
      width: 360,
      height: 640,
      slideCount: film.slides.length,
    );
  }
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
  String visibility = 'family',
  String? ownerId,
  String? companionIdsJson,
  double? lat,
  double? lng,
  String photosJson = '[]',
}) =>
    {
      'id': id,
      'city_name': city,
      'province': province,
      'country': country,
      'start_date': start,
      'end_date': end,
      'notes': notes,
      'visibility': visibility,
      'owner_id': ?ownerId,
      'companion_ids_json': ?companionIdsJson,
      'photo_urls_json': photosJson,
      'visit_type': ?visitType,
      'transport_mode': ?transportMode,
      'lat': ?lat,
      'lng': ?lng,
    };

final List<Map<String, dynamic>> _sampleTrips = [
  _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05',
      notes: encodeTripNotes(title: '熊猫基地', notes: '看了花花'),
      visitType: 'business',
      transportMode: 'plane',
      photosJson: '["https://example.invalid/a.jpg"]'),
  _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14',
      notes: encodeTripNotes(title: '西湖', notes: ''), transportMode: 'train'),
  _trip('t3', '成都', '四川', '2026-06-01', '2026-06-03',
      notes: encodeTripNotes(title: '宽窄巷子', notes: '喝茶'), visitType: 'travel', transportMode: 'car'),
  _trip('t4', '阿坝', '四川', '2025-10-02', '2025-10-04',
      notes: encodeTripNotes(title: '九寨沟', notes: ''), visitType: 'residence', transportMode: 'car'),
  _trip('t5', '东京', '日本', '2025-07-01', '2025-07-05',
      country: '日本', notes: encodeTripNotes(title: '浅草寺', notes: ''), lat: 35.6762, lng: 139.6503, transportMode: 'plane'),
];

String encodeTripNotes({required String title, String notes = ''}) =>
    '〔LifeOS足迹〕${jsonEncode({'title': title})}\n$notes';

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

  // =========================================================================
  // F1 表达：省→市下钻 + 数据来源 / 估算标注
  // =========================================================================
  group('F1 省→市下钻', () {
    test('纯函数：复用城市标记给出次数/停留/最近到访/类型/交通，含无坐标城市且排序稳定', () {
      final marks = buildTravelCityMarks(trips: _sampleTrips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      final details = buildProvinceCityDetails(marks, '四川');
      expect(details.length, 2, reason: '成都 + 阿坝（无坐标也属于四川城市，与统计口径一致）');
      expect(details.first.name, '成都');
      expect(details.first.mark.visitCount, 2);
      expect(details.first.mark.stayDays, 8);
      expect(details.first.lastVisitText, '最近 2026-06-01');
      expect(details.first.visitTypesText, '出差、游玩');
      expect(details.first.transportText, '飞机、自驾');
      expect(details.first.headline, '成都 · 2次 · 8天');
      final aba = details.firstWhere((d) => d.name == '阿坝');
      expect(aba.mark.located, isFalse);
      expect(aba.detailLine, contains('待补坐标'));
      expect(aba.lastVisitText, '最近 2025-10-02');
      // 未点亮省份返回空。
      expect(buildProvinceCityDetails(marks, '新疆'), isEmpty);
      // 数据来源 / 估算标注常量化且非空。
      expect(kTravelBasemapSourceNote, contains('DataV.GeoAtlas'));
      expect(kTravelCityCoordSourceNote, contains('WGS-84'));
      expect(kTravelCityCoordSourceNote, contains('GCJ-02'));
      expect(kTravelMileageEstimateNote, contains('估算'));
    });

    testWidgets('点省份 → 弹层列出每城次数/停留/最近到访/类型/交通 + 来源标注', (tester) async {
      final marks = buildTravelCityMarks(trips: _sampleTrips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      final tapped = <String>[];
      await tester.pumpWidget(wrap(TravelFootprintView(
        trips: _sampleTrips,
        marks: marks,
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
        onCityTap: (c) => tapped.add(c.key),
        disableAnimations: true,
      )));
      await settleGeo(tester);
      expect(tester.takeException(), isNull);

      final provTarget = find.byKey(const ValueKey('travel-footprint-province-四川'));
      final rect = tester.getRect(provTarget);
      await tester.tapAt(rect.topLeft + const Offset(2, 2));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-footprint-province-sheet')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-sheet-city-四川|成都')), findsOneWidget);
      final detail = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-sheet-city-detail-四川|成都'))).data!;
      expect(detail, contains('最近 2026-06-01'));
      expect(detail, contains('出差'));
      expect(detail, contains('飞机'));
      // 无坐标城市也出现在省内下钻里。
      expect(find.byKey(const ValueKey('travel-footprint-sheet-city-?|四川|阿坝')), findsOneWidget);
      final note = tester.widget<Text>(find.byKey(const ValueKey('travel-footprint-source-note'))).data!;
      expect(note, contains('DataV.GeoAtlas'));
      expect(note, contains('WGS-84'));

      await tester.tap(find.byKey(const ValueKey('travel-footprint-sheet-city-四川|成都')));
      await tester.pumpAndSettle();
      expect(tapped, ['四川|成都']);
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // F2 叙事：时间轴 ↔ 地图镜头联动、缺照片占位
  // =========================================================================
  group('F2 镜头联动', () {
    Future<void> pumpTravel(WidgetTester tester, AppState state, {bool lowMemory = false}) async {
      tester.view.physicalSize = const Size(1080, 7200);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: TravelPage(state: state, disableMapAnimations: true, globeLowMemoryHint: lowMemory),
      ));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 140));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 400));
      final handle = find.byKey(const ValueKey('travel-sheet-handle'));
      for (var i = 0; i < 2; i++) {
        await tester.tap(handle);
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 60));
    }

    testWidgets('时间轴点「地图」聚焦城市：自绘足迹视图放大 ≥2.2×、抽屉收起、展开城市故事；缺照片有占位', (tester) async {
      final state = _FakeAppState([
        _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05', notes: encodeTripNotes(title: '熊猫基地')),
        _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: encodeTripNotes(title: '西湖')),
      ]);
      addTearDown(state.dispose);
      await pumpTravel(tester, state);
      expect(tester.takeException(), isNull);

      final toggle = find.byKey(const ValueKey('travel-timeline-toggle'));
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-timeline-view')), findsOneWidget);

      final locate = find.byKey(const ValueKey('travel-trip-locate-t1'));
      expect(locate, findsOneWidget);
      await tester.ensureVisible(locate);
      await tester.pumpAndSettle();
      await tester.tap(locate);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 抽屉回到收起 16%，露出地图。
      final handle = find.byKey(const ValueKey('travel-sheet-handle'));
      final sheetTop = tester.getRect(handle).top;
      expect(sheetTop, closeTo(2400 * (1 - 0.16), 3.0));
      // 自绘足迹视图镜头放大到 ≥ 2.2×。
      final fpState = tester.state<TravelFootprintViewState>(find.byType(TravelFootprintView));
      expect(fpState.currentScale, greaterThanOrEqualTo(2.2));
      // 重新展开抽屉：选中该城并展示城市故事；缺照片显示占位。
      for (var i = 0; i < 2; i++) {
        await tester.tap(handle);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-city-story')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('travel-city-story-name'))).data, '成都');
      expect(find.byKey(const ValueKey('travel-city-photo-placeholder')), findsOneWidget);

      // 城市清单 chip 选中另一城：镜头跟随切换并放大。
      await tester.tap(find.byKey(const ValueKey('travel-city-story-back')));
      await tester.pumpAndSettle();
      final chip = find.byKey(const ValueKey('travel-city-chip-浙江|杭州'));
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(find.byKey(const ValueKey('travel-city-story-name'))).data, '杭州');
      expect(tester.state<TravelFootprintViewState>(find.byType(TravelFootprintView)).currentScale,
          greaterThanOrEqualTo(2.2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('洞察卡带估算与来源标注；快捷入口含年度短片', (tester) async {
      final state = _FakeAppState(_sampleTrips);
      addTearDown(state.dispose);
      await pumpTravel(tester, state);
      expect(find.byKey(const ValueKey('travel-annual-film-btn')), findsOneWidget);
      final statsLine = tester.widget<Text>(find.byKey(const ValueKey('travel-stats-insights'))).data!;
      expect(statsLine, contains('估算'));
      final sourceNote = tester.widget<Text>(find.byKey(const ValueKey('travel-data-source-note'))).data!;
      expect(sourceNote, contains('DataV.GeoAtlas'));
      expect(sourceNote, contains('估算'));
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // F3 统计：家庭合计去重、同行不重复累计
  // =========================================================================
  group('F3 家庭统计去重', () {
    test('dedupeTripsForTotals：同 id 去重；无 id 历史行按内容签名去重；不同 id 保留', () {
      final rows = <Map<String, dynamic>>[
        _trip('a', '成都', '四川', '2026-05-01', '2026-05-03'),
        _trip('a', '成都', '四川', '2026-05-01', '2026-05-03'),
        {'city_name': '杭州', 'province': '浙江', 'start_date': '2026-01-01', 'end_date': '2026-01-02', 'notes': ''},
        {'city_name': '杭州', 'province': '浙江', 'start_date': '2026-01-01', 'end_date': '2026-01-02', 'notes': ''},
        _trip('b', '成都', '四川', '2026-05-01', '2026-05-03'),
      ];
      final out = dedupeTripsForTotals(rows);
      expect(out.length, 3);
      expect(out.where((r) => r['id'] == 'a').length, 1);
      expect(out.where((r) => r['id'] == 'b').length, 1);
    });

    test('同行不重复累计家庭总数：owner + 同行各记 1 次参与，但家庭合计行程/停留只算一次', () {
      final members = [
        {'id': 'm1', 'name': '甲'},
        {'id': 'm2', 'name': '乙'},
      ];
      final trips = [
        _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05',
            ownerId: 'm1', companionIdsJson: '["m2"]'),
        _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14', ownerId: 'm2'),
        // 乙的仅自己行程：全家视图不可见。
        _trip('t3', '东京', '日本', '2026-07-01', '2026-07-05',
            country: '日本', ownerId: 'm2', visibility: 'self'),
        // 重复的 t1 行（同 id）。
        _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05',
            ownerId: 'm1', companionIdsJson: '["m2"]'),
      ];
      final participants = [
        {'trip_id': 't1', 'member_id': 'm2', 'status': 'confirmed'},
      ];
      final totals = computeTravelFamilyTotals(
        trips: trips,
        participants: participants,
        members: members,
        currentMemberId: 'm1',
        view: 'all',
        today: DateTime(2026, 12, 1),
        knownProvinceShortNames: const ['四川', '浙江', '北京'],
      );
      expect(totals.duplicateRowsRemoved, 1);
      expect(totals.familyTripCount, 2, reason: '成都同行行程 + 乙的杭州行程；self 行程不进全家');
      expect(totals.stats.totalStayDays, 5 + 3, reason: '同行行程的停留只算一次，不因两位参与者翻倍');
      expect(totals.stats.totalMileageKm, greaterThan(0));
      expect(totals.memberTripCount('m1'), 1);
      expect(totals.memberTripCount('m2'), 2);
      expect(totals.summedMemberTripCount, 3);
      expect(totals.summedMemberTripCount, greaterThan(totals.familyTripCount));
      expect(totals.tripsWithCompanions, 1);

      // 我视图（甲）：只看到自己参与的成都行程。
      final mine = computeTravelFamilyTotals(
        trips: trips,
        participants: participants,
        members: members,
        currentMemberId: 'm1',
        view: 'mine',
        today: DateTime(2026, 12, 1),
        knownProvinceShortNames: const ['四川', '浙江'],
      );
      expect(mine.familyTripCount, 1);
      expect(mine.stats.totalStayDays, 5);
    });

    test('连续出行：重叠区间合并，相邻日衔接连续，断档重置', () {
      expect(
        computeLongestTripStreakDays([
          _trip('a', '成都', '四川', '2026-05-01', '2026-05-05'),
          _trip('b', '杭州', '浙江', '2026-05-04', '2026-05-07'),
          _trip('c', '成都', '四川', '2026-05-10', '2026-05-12'),
        ]),
        7,
        reason: '05-01..05-07 连续 7 天；05-10 起断档另算 3 天',
      );
      expect(
        computeLongestTripStreakDays([
          _trip('a', '成都', '四川', '2026-05-01', '2026-05-02'),
          _trip('b', '杭州', '浙江', '2026-05-03', '2026-05-04'),
        ]),
        4,
      );
    });
  });

  // =========================================================================
  // F4 回顾：年度短片模型 / 导出 / 清理
  // =========================================================================
  group('F4 年度短片模型与导出', () {
    final filmTrips = [
      _trip('t1', '成都', '四川', '2026-05-01', '2026-05-05',
          notes: encodeTripNotes(title: '熊猫基地', notes: '看了花花'),
          visitType: 'business',
          transportMode: 'plane',
          photosJson: '["https://example.invalid/a.jpg","https://example.invalid/b.jpg"]'),
      _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14',
          notes: encodeTripNotes(title: '西湖', notes: ''), transportMode: 'train'),
      _trip('t3', '成都', '四川', '2025-10-02', '2025-10-04',
          notes: encodeTripNotes(title: '九寨沟', notes: ''), transportMode: 'car'),
    ];
    final filmMemories = [
      {'id': 'm1', 'trip_id': 't1', 'content': '火锅真香', 'created_at': '2026-05-02T10:00:00'},
      {'id': 'm2', 'trip_id': 't1', 'content': '已删除', 'created_at': '2026-05-03T10:00:00', 'deleted_at': '2026-05-04T10:00:00'},
      {'id': 'm0', 'trip_id': 't1', 'content': '2025 年的回忆', 'created_at': '2025-05-02T10:00:00'},
    ];

    test('分镜顺序与内容：封面/概览/城市卡片/里程/照片/回忆/结尾；按年份与素材筛选', () {
      final film = buildAnnualFilm(
        trips: filmTrips,
        memories: filmMemories,
        knownProvinceShortNames: const ['四川', '浙江', '北京'],
        selection: const AnnualFilmSelection(year: 2026),
        now: DateTime(2026, 12, 1),
      );
      expect(film.yearLabel, '2026 年');
      expect(film.tripCount, 2);
      expect(film.stats.totalStayDays, 5 + 3);
      expect(film.slides.first.kind, 'cover');
      expect(film.slides.last.kind, 'end');
      final kinds = film.slides.map((s) => s.kind).toList();
      expect(kinds, containsAll(<String>['cover', 'summary', 'city', 'photos', 'memories', 'end']));
      final cd = film.slides.firstWhere((s) => s.kind == 'city' && s.title == '成都');
      expect(cd.subtitle, contains('去过 1 次'));
      expect(cd.lines.any((l) => l.contains('看了花花')), isTrue);
      expect(cd.photoUrls, isNotEmpty);
      final summary = film.slides.firstWhere((s) => s.kind == 'summary');
      expect(summary.lines.any((l) => l.contains('估算')), isTrue, reason: '里程 / 最远标注估算');
      final memories = film.slides.firstWhere((s) => s.kind == 'memories');
      expect(memories.lines, ['火锅真香'], reason: '软删与其他年份的回忆不进 2026 短片');
      expect(film.estimatedMileage, isTrue);
      expect(film.totalDurationMs, greaterThan(0));

      // 关闭照片 / 回忆素材。
      final noMedia = buildAnnualFilm(
        trips: filmTrips,
        memories: filmMemories,
        knownProvinceShortNames: const ['四川', '浙江'],
        selection: const AnnualFilmSelection(year: 2026, includePhotos: false, includeMemories: false),
        now: DateTime(2026, 12, 1),
      );
      expect(noMedia.slides.any((s) => s.kind == 'photos'), isFalse);
      expect(noMedia.slides.any((s) => s.kind == 'memories'), isFalse);
      expect(noMedia.slides.any((s) => s.kind == 'city' && s.photoUrls.isNotEmpty), isFalse);

      // 低清档：帧尺寸更小、分镜时长更短。
      final low = buildAnnualFilm(
        trips: filmTrips,
        knownProvinceShortNames: const ['四川', '浙江'],
        selection: const AnnualFilmSelection(year: 2026, quality: AnnualFilmQuality.low),
        now: DateTime(2026, 12, 1),
      );
      expect(annualFilmFrameSize(AnnualFilmQuality.low).w, lessThan(annualFilmFrameSize(AnnualFilmQuality.standard).w));
      expect(low.totalDurationMs, lessThan(buildAnnualFilm(
        trips: filmTrips,
        knownProvinceShortNames: const ['四川', '浙江'],
        selection: const AnnualFilmSelection(year: 2026),
        now: DateTime(2026, 12, 1),
      ).totalDurationMs));
    });

    test('导出器：写 PNG 帧 + storyboard.json（非 MP4）；保存复制到文档；取消 / 残留清理', () async {
      final tmp = Directory.systemTemp.createTempSync('lifeos_film_root_');
      final docs = Directory.systemTemp.createTempSync('lifeos_film_docs_');
      addTearDown(() async {
        await deleteAnnualFilmDirectory(tmp);
        await deleteAnnualFilmDirectory(docs);
      });
      final film = buildAnnualFilm(
        trips: filmTrips,
        memories: filmMemories,
        knownProvinceShortNames: const ['四川', '浙江'],
        selection: const AnnualFilmSelection(year: 2026),
        now: DateTime(2026, 12, 1),
      );
      const exporter = AnnualFilmStoryboardExporter();
      expect(exporter.producesVideo, isFalse);
      expect(exporter.formatLabel, contains('非 MP4'));
      Future<Uint8List> fakeRenderer(AnnualFilmSlide slide, int w, int h, int i) async =>
          Uint8List.fromList(<int>[137, 80, 78, 71, i]);

      final result = await exporter.export(
        film,
        rootDir: tmp,
        renderer: fakeRenderer,
        jobName: 'job1',
      );
      expect(result.producesVideo, isFalse);
      expect(result.slideCount, film.slideCount);
      expect(result.framePaths.length, film.slideCount);
      for (final f in result.framePaths) {
        expect(File(f).existsSync(), isTrue);
      }
      final manifest = jsonDecode(File(result.manifestPath).readAsStringSync()) as Map<String, dynamic>;
      expect(manifest['video'], isFalse);
      expect(manifest['format'], 'png_frame_sequence');
      expect((manifest['slides'] as List).length, film.slideCount);
      expect(manifest['stats']['mileageEstimated'], isTrue);
      expect(result.jobDir.startsWith(tmp.path), isTrue);

      // 取消 / 丢弃：临时目录被删除。
      await discardAnnualFilmExport(result);
      expect(Directory(result.jobDir).existsSync(), isFalse);

      // 再次导出并保存到文档：复制成功且临时目录清理。
      final result2 = await exporter.export(film, rootDir: tmp, renderer: fakeRenderer, jobName: 'job2');
      final savedPath = await saveAnnualFilmExport(result2, documentsDir: docs);
      expect(savedPath.startsWith(docs.path), isTrue);
      expect(File('$savedPath${Platform.pathSeparator}storyboard.json').existsSync(), isTrue);
      expect(Directory(result2.jobDir).existsSync(), isFalse);
      expect(result2.saved, isTrue);

      // 残留清理：只清理 lifeos_annual_film_* 前缀，keep 保留。
      await Directory('${tmp.path}${Platform.pathSeparator}${kAnnualFilmTempPrefix}stale').create(recursive: true);
      final kept = '${tmp.path}${Platform.pathSeparator}${kAnnualFilmTempPrefix}keep';
      await Directory(kept).create(recursive: true);
      await Directory('${tmp.path}${Platform.pathSeparator}other_dir').create(recursive: true);
      final removed = await cleanupAnnualFilmTempRoot(tmp, keep: {kept});
      expect(removed, 1);
      expect(Directory('${tmp.path}${Platform.pathSeparator}${kAnnualFilmTempPrefix}stale').existsSync(), isFalse);
      expect(Directory(kept).existsSync(), isTrue);
      expect(Directory('${tmp.path}${Platform.pathSeparator}other_dir').existsSync(), isTrue);
    });

    testWidgets('年度回顾页：成员/年份/素材选择、预览翻页、自动播放、导出、保存与取消清理', (tester) async {
      tester.view.physicalSize = const Size(1080, 7200);
      final state = _FakeAppState(
        filmTrips,
        memories: filmMemories,
        members: [
          {'id': 'm1', 'name': '甲'},
          {'id': 'm2', 'name': '乙'},
        ],
        me: {'id': 'm1', 'name': '甲'},
      );
      addTearDown(state.dispose);
      final tmp = Directory.systemTemp.createTempSync('lifeos_film_root_ui_');
      final docs = Directory.systemTemp.createTempSync('lifeos_film_docs_ui_');
      addTearDown(() async {
        await deleteAnnualFilmDirectory(tmp);
        await deleteAnnualFilmDirectory(docs);
      });
      final exporter = _FakeFilmExporter(tmp);
      var discardedJobs = 0;

      Future<String> fakeSave(AnnualFilmExportResult job) async {
        final target = Directory('${docs.path}${Platform.pathSeparator}${kAnnualFilmTempPrefix}saved_${exporter.jobs}')
          ..createSync(recursive: true);
        File('${target.path}${Platform.pathSeparator}storyboard.json').writeAsStringSync('{"video":false}');
        final src = Directory(job.jobDir);
        if (src.existsSync()) src.deleteSync(recursive: true);
        return target.path;
      }

      Future<void> fakeDiscard(AnnualFilmExportResult? job) async {
        if (job == null) return;
        discardedJobs++;
        final src = Directory(job.jobDir);
        if (src.existsSync()) src.deleteSync(recursive: true);
      }

      Future<void> pumpPage() async {
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: TextButton(
                  key: const ValueKey('open-annual-review'),
                  onPressed: () => Navigator.of(ctx).push(MaterialPageRoute<void>(
                    builder: (_) => TravelAnnualReviewPage(
                      state: state,
                      exporter: exporter,
                      tempRoot: tmp,
                      documentsDir: docs,
                      saveExport: fakeSave,
                      discardExport: fakeDiscard,
                      now: DateTime(2026, 12, 1),
                      initialSelection: const AnnualFilmSelection(year: 2026),
                    ),
                  )),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('open-annual-review')));
        await tester.pumpAndSettle();
      }

      await pumpPage();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-annual-review-page')), findsOneWidget);
      expect(find.byKey(const ValueKey('annual-film-preview')), findsOneWidget);
      expect(find.byKey(const ValueKey('annual-film-format')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('annual-film-format'))).data, contains('非 MP4'));
      expect(find.byKey(const ValueKey('annual-film-slide-index')), findsOneWidget);

      // 翻页。
      final indexBefore = tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-index'))).data;
      await tester.tap(find.byKey(const ValueKey('annual-film-next')));
      await tester.pump();
      expect(tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-index'))).data, isNot(indexBefore));
      // 自动播放：等待一个分镜时长后自动前进；暂停后不再前进。
      await tester.tap(find.byKey(const ValueKey('annual-film-play')));
      await tester.pump();
      final beforeAuto = tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-index'))).data;
      await tester.pump(const Duration(milliseconds: 2800));
      await tester.pump();
      final afterAuto = tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-index'))).data;
      expect(afterAuto, isNot(beforeAuto));
      await tester.tap(find.byKey(const ValueKey('annual-film-play')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 3000));

      // 选成员：乙（无行程）→ 预览变为 0 段行程。
      await tester.tap(find.byKey(const ValueKey('annual-film-member-m2')));
      await tester.pump();
      final coverSub = tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-subtitle'))).data!;
      expect(coverSub, contains('0 段行程'));
      // 切回全家 + 2025 年 → 1 段行程（成都 2025）。
      await tester.tap(find.byKey(const ValueKey('annual-film-scope-all')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('annual-film-year-2025')));
      await tester.pump();
      final sub2025 = tester.widget<Text>(find.byKey(const ValueKey('annual-film-slide-subtitle'))).data!;
      expect(sub2025, contains('1 段行程'));
      // 切回 2026 再导出。
      await tester.tap(find.byKey(const ValueKey('annual-film-year-2026')));
      await tester.pump();

      final exportBtn = find.byKey(const ValueKey('annual-film-export'));
      await tester.ensureVisible(exportBtn);
      await tester.pump();
      await tester.tap(exportBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('annual-film-export-result')), findsOneWidget);
      final jobPath = tester.widget<Text>(find.byKey(const ValueKey('annual-film-export-path'))).data!;
      expect(Directory(jobPath).existsSync(), isTrue);

      final saveBtn = find.byKey(const ValueKey('annual-film-save'));
      await tester.ensureVisible(saveBtn);
      await tester.pump();
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('annual-film-saved')), findsOneWidget);
      expect(Directory(jobPath).existsSync(), isFalse, reason: '保存后临时目录被清理');
      expect(tester.takeException(), isNull);

      // 取消：导出后点关闭 → 临时目录清理。
      await tester.tap(find.byKey(const ValueKey('annual-film-year-2025')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('annual-film-year-2026')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('annual-film-export')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('annual-film-export')));
      await tester.pumpAndSettle();
      final jobPath2 = tester.widget<Text>(find.byKey(const ValueKey('annual-film-export-path'))).data!;
      expect(Directory(jobPath2).existsSync(), isTrue);
      await tester.tap(find.byKey(const ValueKey('annual-film-cancel')));
      await tester.pumpAndSettle();
      expect(find.byType(TravelAnnualReviewPage), findsNothing);
      expect(discardedJobs, greaterThanOrEqualTo(1));
      expect(Directory(jobPath2).existsSync(), isFalse, reason: '取消后临时目录被清理');
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // F5 立体视图：投影 / 夹取 / 弧线 / 降级 / 交互 / 页面开关
  // =========================================================================
  group('F5 3D 正交地球', () {
    test('投影：球心映射到画布中心；正东 90° 在右缘；北极在上；背面不可见', () {
      const center = Offset(100, 100);
      const radius = 50.0;
      final c = projectGlobePoint(
        lat: 0, lng: 0, centerLat: 0, centerLng: 0, radius: radius, center: center,
      );
      expect(c.offset.dx, closeTo(100, 1e-9));
      expect(c.offset.dy, closeTo(100, 1e-9));
      expect(c.depth, closeTo(1, 1e-9));
      expect(c.visible, isTrue);

      final east = projectGlobePoint(
        lat: 0, lng: 90, centerLat: 0, centerLng: 0, radius: radius, center: center,
      );
      expect(east.offset.dx, closeTo(150, 1e-9));
      expect(east.offset.dy, closeTo(100, 1e-9));
      expect(east.depth, closeTo(0, 1e-9));

      final north = projectGlobePoint(
        lat: 90, lng: 0, centerLat: 0, centerLng: 0, radius: radius, center: center,
      );
      expect(north.offset.dx, closeTo(100, 1e-9));
      expect(north.offset.dy, closeTo(50, 1e-9));
      expect(north.depth, closeTo(0, 1e-9));

      final east60 = projectGlobePoint(
        lat: 0, lng: 60, centerLat: 0, centerLng: 0, radius: radius, center: center,
      );
      expect(east60.offset.dx, closeTo(100 + 50 * 0.8660254, 1e-4));
      expect(east60.depth, closeTo(0.5, 1e-4));

      final back = projectGlobePoint(
        lat: 0, lng: 180, centerLat: 0, centerLng: 0, radius: radius, center: center,
      );
      expect(back.depth, closeTo(-1, 1e-9));
      expect(back.visible, isFalse);

      // 缩放：半径 × zoom；中心平移。
      final zoomed = projectGlobePoint(
        lat: 0, lng: 60, centerLat: 0, centerLng: 0, radius: radius, center: center, zoom: 2,
      );
      expect(zoomed.offset.dx, closeTo(100 + 100 * 0.8660254, 1e-4));
      expect(zoomed.offset.dy, closeTo(100, 1e-9));
    });

    test('旋转 / 缩放夹取：经度归一 [-180,180)，纬度 ±80°，缩放 0.9–3.2', () {
      expect(normalizeGlobeLongitude(190), closeTo(-170, 1e-9));
      expect(normalizeGlobeLongitude(-190), closeTo(170, 1e-9));
      expect(normalizeGlobeLongitude(540), closeTo(-180, 1e-9));
      expect(normalizeGlobeLongitude(104), closeTo(104, 1e-9));
      expect(clampGlobeLatitude(89), 80);
      expect(clampGlobeLatitude(-89), -80);
      expect(clampGlobeLatitude(32), 32);
      expect(clampGlobeZoom(0.1), 0.9);
      expect(clampGlobeZoom(99), 3.2);
      expect(clampGlobeZoom(double.nan), kGlobeInitialZoom);

      // 向右拖 → 中心经度减小；向下拖 → 中心纬度增大；越界夹取。
      final right = rotateGlobeByDrag(centerLat: 30, centerLng: 100, dx: 50, dy: 0, radius: 100, zoom: 1);
      expect(right.lng, lessThan(100));
      expect(right.lat, 30);
      final down = rotateGlobeByDrag(centerLat: 30, centerLng: 100, dx: 0, dy: 50, radius: 100, zoom: 1);
      expect(down.lat, greaterThan(30));
      expect(down.lng, 100);
      final clamped = rotateGlobeByDrag(centerLat: 75, centerLng: 178, dx: -400, dy: 400, radius: 100, zoom: 1);
      expect(clamped.lat, 80);
      expect(clamped.lng, lessThanOrEqualTo(180));
      expect(clamped.lng, greaterThan(-180));
    });

    test('大圆弧线：端点 / 中点插值；按筛选后的 routes 生成并保留交通方式', () {
      final mid = interpolateGreatCircle(0, 0, 0, 90, 0.5);
      expect(mid.lat, closeTo(0, 1e-6));
      expect(mid.lng, closeTo(45, 1e-6));
      final start = interpolateGreatCircle(30, 104, 30.27, 120.15, 0);
      expect(start.lat, closeTo(30, 1e-6));
      expect(start.lng, closeTo(104, 1e-6));
      final end = interpolateGreatCircle(30, 104, 30.27, 120.15, 1);
      expect(end.lat, closeTo(30.27, 1e-6));
      expect(end.lng, closeTo(120.15, 1e-6));

      final marks = buildTravelCityMarks(trips: _sampleTrips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      final arcs = buildGlobeArcs(marks, samplesPerSegment: 8);
      // 2026：杭州(03-12) → 成都(05-01) → 成都(06-01 同城合并)；2025：东京(07-01) → 阿坝无坐标不上图。
      expect(arcs.length, 1);
      expect(arcs.single.year, 2026);
      expect(arcs.single.mode, 'plane');
      expect(arcs.single.points.length, 9);
      expect(arcs.single.fromKey, '浙江|杭州');
      expect(arcs.single.toKey, '四川|成都');
      expect(arcs.single.points.first.lng, closeTo(120.1551, 1e-3));
      expect(arcs.single.points.last.lng, closeTo(104.0668, 1e-2));

      // 筛选到 2025 年后只剩 1 座可上图城市（东京），没有航线（同一可见集合）。
      final only2025 = _sampleTrips.where((t) => (t['start_date'] as String).startsWith('2025')).toList();
      final marks2025 = buildTravelCityMarks(trips: only2025, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      expect(buildGlobeArcs(marks2025), isEmpty);
      expect(marks2025.pins.map((c) => c.name), ['东京']);
    });

    test('降级判定：关闭 / 低内存设备 / 渲染不可用 / 内存不足 → 回退二维；否则保留 3D', () {
      expect(shouldUseGlobeFallback(globeEnabled: false), isTrue);
      expect(shouldUseGlobeFallback(globeEnabled: true), isFalse);
      expect(shouldUseGlobeFallback(globeEnabled: true, lowMemoryDevice: true), isTrue);
      expect(shouldUseGlobeFallback(globeEnabled: true, renderingAvailable: false), isTrue);
      expect(shouldUseGlobeFallback(globeEnabled: true, availableMemoryMb: kGlobeMinMemoryMb - 1), isTrue);
      expect(shouldUseGlobeFallback(globeEnabled: true, availableMemoryMb: kGlobeMinMemoryMb + 100), isFalse);
    });

    testWidgets('地球组件：渲染、拖动旋转、滚轮缩放（夹取）、点城市回调、选中城市飞越', (tester) async {
      final marks = buildTravelCityMarks(trips: _sampleTrips, knownProvinceShortNames: kTravelKnownProvinceShortNames);
      final tapped = <String>[];
      await tester.pumpWidget(wrap(TravelGlobeView(
        trips: _sampleTrips,
        marks: marks,
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
        onCityTap: (c) => tapped.add(c.key),
        disableAnimations: true,
      )));
      await settleGeo(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('travel-globe-view')), findsOneWidget);
      final state = tester.state<TravelGlobeViewState>(find.byType(TravelGlobeView));
      expect(state.centerLat, kGlobeInitialLat);
      expect(state.centerLng, kGlobeInitialLng);
      expect(state.zoom, kGlobeInitialZoom);

      // 拖动旋转：向左拖 → 中心经度增大；纬度在夹取内。
      final canvas = find.byKey(const ValueKey('travel-globe-gesture'));
      await tester.drag(canvas, const Offset(-80, 0));
      await tester.pump();
      expect(state.centerLng, greaterThan(kGlobeInitialLng));
      // 大幅拖动 → 纬度被夹取到 ±80（向上拖到 -80，再向下拖到 +80）。
      await tester.drag(canvas, const Offset(0, -5000));
      await tester.pump();
      expect(state.centerLat, kGlobeMinLat);
      await tester.drag(canvas, const Offset(0, 8000));
      await tester.pump();
      expect(state.centerLat, kGlobeMaxLat);

      // 滚轮缩放并夹取上限。
      final center = tester.getCenter(canvas);
      final mouse = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(center));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -1200)));
      await tester.pump();
      expect(state.zoom, kGlobeMaxZoom);
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 12000)));
      await tester.pump();
      expect(state.zoom, kGlobeMinZoom);

      // 重置视角后点杭州光点 → onCityTap。
      state.resetView();
      await tester.pump();
      final rect = tester.getRect(find.byKey(const ValueKey('travel-globe-canvas')));
      final radius = rect.shortestSide * 0.42;
      final p = projectGlobePoint(
        lat: 30.2741,
        lng: 120.1551,
        centerLat: state.centerLat,
        centerLng: state.centerLng,
        radius: radius,
        center: Offset(rect.width / 2, rect.height / 2),
        zoom: state.zoom,
      );
      await tester.tapAt(rect.topLeft + p.offset);
      await tester.pump(const Duration(milliseconds: 400));
      expect(tapped, ['浙江|杭州']);

      // 选中城市 → 相机飞越（测试环境无动画直接跳转）。
      await tester.pumpWidget(wrap(TravelGlobeView(
        trips: _sampleTrips,
        marks: marks,
        knownProvinceShortNames: kTravelKnownProvinceShortNames,
        selectedCityKey: '浙江|杭州',
        disableAnimations: true,
      )));
      await settleGeo(tester);
      final state2 = tester.state<TravelGlobeViewState>(find.byType(TravelGlobeView));
      expect(state2.centerLat, closeTo(30.2741, 1e-3));
      expect(state2.centerLng, closeTo(120.1551, 1e-3));
      expect(state2.zoom, greaterThanOrEqualTo(1.8));
      expect(tester.takeException(), isNull);
    });

    testWidgets('页面开关：进入 3D 使用同一筛选、返回二维保留筛选；低内存回退二维', (tester) async {
      tester.view.physicalSize = const Size(1080, 7200);
      final state = _FakeAppState([
        _trip('t1', '成都', '四川', '2025-05-01', '2025-05-05', notes: encodeTripNotes(title: '熊猫基地')),
        _trip('t2', '杭州', '浙江', '2026-03-12', '2026-03-14', notes: encodeTripNotes(title: '西湖')),
      ]);
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: TravelPage(state: state, disableMapAnimations: true),
      ));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 140));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 400));
      final handle = find.byKey(const ValueKey('travel-sheet-handle'));
      for (var i = 0; i < 2; i++) {
        await tester.tap(handle);
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 60));

      // 选 2025 年（只看成都）。
      await tester.tap(find.byKey(const ValueKey('travel-year-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('travel-year-2025')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('travel-footprint-city-四川|成都')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsNothing);

      // 进入 3D：使用同一筛选（只有成都），二维足迹视图被替换。
      await tester.tap(find.byKey(const ValueKey('travel-map-globe-toggle')));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byKey(const ValueKey('travel-globe-view')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsNothing);
      final globe = tester.widget<TravelGlobeView>(find.byType(TravelGlobeView));
      expect(globe.trips.length, 1);
      expect(globe.marks.pins.map((c) => c.name), ['成都']);
      expect(find.byKey(const ValueKey('travel-globe-stats')), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 3D 内「返回二维」：回到足迹视图且年份筛选不变。
      await tester.tap(find.byKey(const ValueKey('travel-globe-fallback')));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byKey(const ValueKey('travel-globe-view')), findsNothing);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const ValueKey('travel-year-current'))).data, '2025年');
      expect(find.byKey(const ValueKey('travel-footprint-city-四川|成都')), findsOneWidget);
      expect(find.byKey(const ValueKey('travel-footprint-city-浙江|杭州')), findsNothing);
      expect(tester.takeException(), isNull);

      // 低内存提示：点开关不创建 3D，保留二维。
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF0F766E)),
        home: TravelPage(state: state, disableMapAnimations: true, globeLowMemoryHint: true),
      ));
      await tester.pump();
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 140));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(const ValueKey('travel-map-globe-toggle')));
      await tester.pump();
      expect(find.byKey(const ValueKey('travel-globe-view')), findsNothing);
      expect(find.byKey(const ValueKey('travel-footprint-view')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
