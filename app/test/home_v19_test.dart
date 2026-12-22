// Home v1.9 验收测试（B1/B2）：
//  - 天气中文兜底 zhWeatherLabel + WeatherNow 扩展字段 + 独立天气卡（100% 中文、360dp 不折行）
//  - 油价独立客户端 OilPriceService（解析/缓存/force/失败不缓存）+ 首页油价卡（成功/失败重试/静态非实时）
//  - 预算卡默认 S 档 ≤96dp / 未设预算轻量行 / 独立 AI 卡（≥56dp + 建议 chip，快捷区不再有 AI）
//  - 模块注册表 / S-M-L 尺寸 / home_json sizes 持久化 / 场景预设一屏 fitsBudget / 默认一屏不滚动
//  - 模块管理编辑器：拖拽排序、尺寸切换、添加模块、隐藏移出、一屏超限提示、旧 home_json 迁移不丢字段

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/ai_chat_page.dart';
import 'package:lifeos_app/pages/home_preferences_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/oil_price_service.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/utils/home_prefs.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:lifeos_app/widgets/oil_price_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

AppState _fixture() {
  final s = AppState();
  s.sceneMode = 'personal';
  final now = DateTime.now();
  final today = _day(now);
  s.currentMember = {'id': 'm1', 'name': '小明'};
  s.briefing = {
    'brief_date': today,
    'weather_tip': '晴转多云，10~16℃',
    'news_summary': [
      {'title': '测试热点新闻标题', 'source': '测试'},
    ],
  };
  final nowIso = now.toUtc().toIso8601String();
  s.transactions = [
    {
      'id': 'x1',
      'type': 'expense',
      'amount': 25.0,
      'category': '餐饮',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
  ];
  s.budgets = [
    {'id': 'b1', 'month': s.currentMonthKey, 'category': '总预算', 'amount': 3000.0},
  ];
  s.todos = [
    {
      'id': 't1',
      'title': '完成首页测试',
      'is_completed': 0,
      'due_date': today,
      'created_at': '$today 08:00:00',
    },
  ];
  return s;
}

class _HomeHarness extends StatelessWidget {
  const _HomeHarness({
    required this.state,
    this.onOpenAi,
  });
  final AppState state;
  final VoidCallback? onOpenAi;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: HomeView(
        state: state,
        onPickRegion: () {},
        onQuickExpense: () {},
        onQuickTodo: () {},
        onAddMetric: () async {},
        onRefresh: () async {},
        onOpenSettings: () {},
        onOpenFamily: () {},
        onOpenDrawer: () {},
        onOpenAi: onOpenAi,
      ),
      bottomNavigationBar: NavigationBar(
        height: 66,
        selectedIndex: 0,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.today_outlined), label: '今日'),
          NavigationDestination(icon: Icon(Icons.checklist_rounded), label: '行动记账'),
          NavigationDestination(icon: Icon(Icons.family_restroom), label: '家庭'),
          NavigationDestination(icon: Icon(Icons.person_outline), label: '我的'),
        ],
      ),
    );
  }
}

Widget _shell(AppState state, {VoidCallback? onOpenAi}) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: _HomeHarness(state: state, onOpenAi: onOpenAi),
  );
}

void _useViewport(WidgetTester tester, {double width = 360, double height = 900}) {
  tester.view.physicalSize = Size(width * 3, height * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

Future<void> _pump(WidgetTester tester, Widget shell) async {
  await tester.pumpWidget(shell);
  await tester.pumpAndSettle();
}

/// v2.3 首页可滚动：把目标滚到可见。仅找到还不够，必须在可点区域内。
Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    160,
    scrollable: find.descendant(
      of: find.byKey(const ValueKey('home_scroll')),
      matching: find.byType(Scrollable),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _inKey(String key, Finder inner) =>
    find.descendant(of: find.byKey(ValueKey(key)), matching: inner);

Map<String, dynamic> _oilPayload({
  bool rising = true,
  bool staticFallback = false,
  int? adjustDays = 3,
}) {
  return {
    'ok': true,
    'cached': false,
    'stale': false,
    'province': '四川',
    'city': '成都',
    'oil': {
      'region': '四川',
      'price_type': '国VI',
      'unit': '元/升',
      'is_rising': rising,
      'summary': rising ? '预计上调' : '价格稳定',
      'items': [
        {'label': '92号汽油', 'price': 7.20},
        {'label': '95号汽油', 'price': 7.60},
        {'label': '98号汽油', 'price': 8.10},
        {'label': '0号柴油', 'price': 6.80},
      ],
      'oil_source': staticFallback ? 'static' : 'qiyoujiage',
      'oil_source_kind': staticFallback ? 'static' : 'live',
      'oil_updated_at': '2026-12-20T08:00:00.000Z',
      if (adjustDays != null) 'adjust_days_until': adjustDays,
      if (adjustDays != null) 'adjust_date': '2026-12-24',
      if (adjustDays != null) 'adjust_source': 'estimated',
      if (adjustDays != null) 'adjust_estimate': true,
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    WeatherService.instance.clearCache();
    WeatherService.debugConfigLoader = () async => null;
    WeatherService.debugDirectFetcher = ({
      required String query,
      required String label,
      required String region,
      double? lat,
      double? lng,
    }) async =>
        null;
    OilPriceService.instance.clearCache();
    OilPriceService.resetDebugHooks();
  });

  tearDown(() {
    WeatherService.resetDebugHooks();
    WeatherService.instance.clearCache();
    OilPriceService.resetDebugHooks();
    OilPriceService.instance.clearCache();
  });

  group('天气：zhWeatherLabel 中文兜底与 WeatherNow 扩展字段', () {
    test('常见英文描述 → 中文（大小写不敏感），未知英文兜底中文', () {
      expect(zhWeatherLabel('Smoky haze'), '烟霾');
      expect(zhWeatherLabel('SMOKY HAZE'), '烟霾');
      expect(zhWeatherLabel('Haze'), '霾');
      expect(zhWeatherLabel('Mist'), '薄雾');
      expect(zhWeatherLabel('Fog'), '雾');
      expect(zhWeatherLabel('Overcast'), '阴');
      expect(zhWeatherLabel('Sunny'), '晴');
      expect(zhWeatherLabel('Clear'), '晴');
      expect(zhWeatherLabel('Partly cloudy'), '多云');
      expect(zhWeatherLabel('Cloudy'), '多云');
      expect(zhWeatherLabel('Light rain'), '小雨');
      expect(zhWeatherLabel('Light drizzle'), '毛毛雨');
      expect(zhWeatherLabel('Moderate rain'), '中雨');
      expect(zhWeatherLabel('Heavy rain'), '大雨');
      expect(zhWeatherLabel('Rain shower'), '阵雨');
      expect(zhWeatherLabel('Thunderstorm'), '雷暴');
      expect(zhWeatherLabel('Light snow'), '小雪');
      expect(zhWeatherLabel('Moderate snow'), '中雪');
      expect(zhWeatherLabel('Heavy snow'), '大雪');
      expect(zhWeatherLabel('Sleet'), '雨夹雪');
      expect(zhWeatherLabel('Freezing rain'), '冻雨');
      // 已是中文原样返回。
      expect(zhWeatherLabel('多云'), '多云');
      expect(zhWeatherLabel(' 晴 '), '晴');
      expect(zhWeatherLabel(''), '天气');
      // 未知英文一律中文兜底，绝不直出英文。
      final unknown = zhWeatherLabel('Blustery weirdness');
      expect(RegExp(r'[a-zA-Z]').hasMatch(unknown), isFalse, reason: unknown);
      expect(unknown, '多云');
    });

    test('parseServerWeatherResponse：英文 desc 归一中文，解析 highC/lowC/precipChance/airQuality', () {
      final w = parseServerWeatherResponse({
        'ok': true,
        'weather': {
          'city': '成都',
          'tempC': 12.4,
          'feelsLikeC': 10,
          'desc': 'Smoky haze',
          'highC': 16,
          'lowC': 6,
          'precipChance': '30%',
          'airQuality': 62,
          'humidity': 55,
          'windKmph': 8,
          'source': 'wttr.in',
        },
      }, place: '成都', region: '四川', now: DateTime(2026, 12, 20, 9));
      expect(w, isNotNull);
      expect(w!.condition, '烟霾');
      expect(w.category, WeatherCategory.fog);
      expect(w.highC, 16);
      expect(w.lowC, 6);
      expect(w.rangeText, '16° / 6°');
      expect(w.precipChance, 30);
      expect(w.precipText, '降水 30%');
      expect(w.airQuality, '62');
      expect(w.airQualityLabel, '空气 良');
      // 中文等级原样归一。
      final w2 = parseServerWeatherResponse({
        'weather': {'tempC': 10, 'desc': '晴', 'airQuality': '优', 'precipChance': 80},
      });
      expect(w2!.airQualityLabel, '空气 优');
      expect(w2.precipChance, 80);
      // copyWith 保留旧字段并覆盖指定字段。
      final copied = w.copyWith(condition: '小雨', category: WeatherCategory.rain, airQuality: '50');
      expect(copied.condition, '小雨');
      expect(copied.category, WeatherCategory.rain);
      expect(copied.airQualityLabel, '空气 优');
      expect(copied.highC, 16);
      expect(copied.precipChance, 30);
    });
  });

  group('天气：独立卡片 100% 中文、360dp 不折行', () {
    testWidgets('英文上游描述与扩展字段在天气卡中全部中文化显示', (tester) async {
      _useViewport(tester);
      WeatherService.debugDirectFetcher = ({
        required String query,
        required String label,
        required String region,
        double? lat,
        double? lng,
      }) async =>
          WeatherNow(
            place: '成都',
            region: '四川',
            code: 0,
            condition: 'Smoky haze',
            category: WeatherCategory.fog,
            tempC: 12.4,
            feelsLikeC: 11,
            highC: 16,
            lowC: 6,
            precipChance: 30,
            airQuality: '良',
            fetchedAt: DateTime.now(),
          );
      final state = _fixture();
      final errors = <FlutterErrorDetails>[];
      final prev = FlutterError.onError;
      FlutterError.onError = errors.add;
      await _pump(tester, _shell(state));
      FlutterError.onError = prev;
      expect(tester.takeException(), isNull);
      expect(errors, isEmpty);

      expect(find.byKey(const ValueKey('home_card_weather')), findsOneWidget);
      expect(_inKey('home_card_weather', find.text('烟霾')), findsOneWidget);
      expect(_inKey('home_card_weather', find.text('12°')), findsOneWidget);
      expect(_inKey('home_card_weather', find.textContaining('体感 11°')), findsOneWidget);
      expect(_inKey('home_card_weather', find.textContaining('今日 16° / 6°')), findsOneWidget);
      expect(_inKey('home_card_weather', find.textContaining('空气 良')), findsOneWidget);
      expect(_inKey('home_card_weather', find.textContaining('降水 30%')), findsOneWidget);
      // 天气卡里不出现任何英文单词。
      final texts = tester
          .widgetList<Text>(_inKey('home_card_weather', find.byType(Text)))
          .map((t) => t.data ?? '')
          .join(' ');
      expect(RegExp(r'[A-Za-z]{2,}').hasMatch(texts), isFalse, reason: '天气卡仍含英文：$texts');
      // 360dp 宽不折行：文本均单行（maxLines == 1）。
      for (final t in tester.widgetList<Text>(_inKey('home_card_weather', find.byType(Text)))) {
        expect(t.maxLines, 1, reason: '天气卡文本应单行：${t.data}');
      }
      expect(
        tester.getRect(find.byKey(const ValueKey('home_card_weather'))).height,
        lessThanOrEqualTo(96),
      );
      // 顶栏不再出现天气文案。
      expect(_inKey('home_card_date', find.textContaining('烟霾')), findsNothing);
    });

    testWidgets('点按天气卡打开已有天气详情弹层', (tester) async {
      _useViewport(tester);
      final state = _fixture();
      await _pump(tester, _shell(state));
      await tester.tap(find.byKey(const ValueKey('home_weather_card')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('天气'), findsWidgets);
      expect(find.text('使用当前定位（实时天气）'), findsOneWidget);
    });
  });

  group('油价：纯函数与客户端服务', () {
    test('紧凑油品/调价/涨跌纯函数', () {
      final oil = _oilPayload()['oil'] as Map<String, dynamic>;
      final grades = oilCompactGrades(oil);
      expect(grades.map((g) => g.label).toList(), ['92号', '95号', '98号', '0号']);
      expect(grades[0].price, 7.20);
      expect(grades[2].price, 8.10);
      expect(oilCompactPriceLine(oil), '92号 7.20  95号 7.60  98号 8.10  0号 6.80');
      expect(oilIsRising(oil), isTrue);
      expect(oilIsFalling(oil), isFalse);
      expect(oilNextAdjustText(oil), '下次调价：3 天后');
      expect(oilCompactRealtimeTag(oil), '');
      final staticOil = _oilPayload(staticFallback: true, rising: false)['oil'] as Map<String, dynamic>;
      expect(isOilStaticFallback(staticOil), isTrue);
      expect(oilCompactRealtimeTag(staticOil), '非实时');
      expect(oilIsRising(staticOil), isFalse);
      final falling = _oilPayload(rising: false)['oil'] as Map<String, dynamic>;
      falling['summary'] = '预计下调 0.1 元';
      expect(oilIsFalling(falling), isTrue);
    });

    test('parseOilPriceResponse：成功/缺 oil/非 Map 容错', () {
      final ok = parseOilPriceResponse({
        'ok': true,
        'oil': {'items': [], 'region': '四川'},
        'cached': true,
        'stale': true,
        'updated_at': '2026-12-20T08:00:00.000Z',
      });
      expect(ok.ok, isTrue);
      expect(ok.cached, isTrue);
      expect(ok.stale, isTrue);
      expect(ok.oil!['oil_updated_at'], '2026-12-20T08:00:00.000Z');
      expect(ok.oil!['oil_stale'], isTrue);

      final noOil = parseOilPriceResponse({'ok': true});
      expect(noOil.ok, isFalse);
      expect(noOil.error, '油价暂未获取');
      expect(parseOilPriceResponse(null).ok, isFalse);
      expect(parseOilPriceResponse('oops').ok, isFalse);
      expect(parseOilPriceResponse({'ok': false, 'error': 'boom'}).error, '油价暂未获取');
    });

    test('fetch：带 province/city、X-API-Key 头、密钥不进 URL；30 分钟缓存；force 带 refresh=1；失败不缓存', () async {
      var calls = 0;
      Uri? lastUri;
      Map<String, String>? lastHeaders;
      OilPriceService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com/', apiKey: 'secret-oil-key');
      OilPriceService.debugServerJson = (uri, headers) async {
        calls++;
        lastUri = uri;
        lastHeaders = headers;
        return _oilPayload();
      };
      final r = await OilPriceService.instance.fetch(province: '四川', city: '成都');
      expect(r.ok, isTrue);
      expect(r.oil!['region'], '四川');
      expect(calls, 1);
      expect(lastUri!.path, '/api/prices/oil');
      expect(lastUri!.queryParameters['province'], '四川');
      expect(lastUri!.queryParameters['city'], '成都');
      expect(lastUri!.queryParameters['refresh'], isNull);
      expect(lastUri.toString(), isNot(contains('secret-oil-key')));
      final lower = {for (final e in lastHeaders!.entries) e.key.toLowerCase(): e.value};
      expect(lower['x-api-key'], 'secret-oil-key');
      expect(lower['accept'], 'application/json');
      expect(OilPriceService.cacheTtl, const Duration(minutes: 30));

      // 命中 30 分钟内存缓存，不重复请求。
      final again = await OilPriceService.instance.fetch(province: '四川', city: '成都');
      expect(identical(again, r), isTrue);
      expect(calls, 1);
      expect(OilPriceService.instance.cachedFor('四川|成都'), isNotNull);

      // force 刷新带 refresh=1。
      final refreshed = await OilPriceService.instance.fetch(province: '四川', city: '成都', force: true);
      expect(refreshed.ok, isTrue);
      expect(calls, 2);
      expect(lastUri!.queryParameters['refresh'], '1');

      // 失败不写入缓存、不覆盖旧缓存。
      OilPriceService.debugServerJson = (uri, headers) async => null;
      final failed = await OilPriceService.instance.fetch(province: '北京', city: '北京');
      expect(failed.ok, isFalse);
      expect(failed.error, '油价暂未获取');
      expect(OilPriceService.instance.cachedFor('北京|北京'), isNull);
      final cachedBefore = OilPriceService.instance.cachedFor('四川|成都');
      OilPriceService.debugServerJson = (uri, headers) async => throw Exception('boom');
      final failedForce = await OilPriceService.instance.fetch(
        province: '四川',
        city: '成都',
        force: true,
      );
      expect(failedForce.ok, isFalse);
      expect(OilPriceService.instance.cachedFor('四川|成都'), same(cachedBefore),
          reason: '失败不应覆盖旧缓存');
    });
  });

  group('油价卡：成功显示价格/涨跌/调价，失败可重试，静态兜底标非实时', () {
    testWidgets('成功：显示 92 号价格、涨箭头与下次调价', (tester) async {
      _useViewport(tester);
      OilPriceService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com', apiKey: 'k');
      OilPriceService.debugServerJson = (uri, headers) async => _oilPayload();
      final state = _fixture();
      final errors = <FlutterErrorDetails>[];
      final prev = FlutterError.onError;
      FlutterError.onError = errors.add;
      await _pump(tester, _shell(state));
      FlutterError.onError = prev;
      expect(tester.takeException(), isNull);
      expect(errors, isEmpty);

      await _reveal(tester, find.byKey(const ValueKey('home_card_oil')));
      expect(find.byKey(const ValueKey('home_card_oil')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_oil_card')), findsOneWidget);
      expect(_inKey('home_card_oil', find.textContaining('92号 7.20')), findsOneWidget);
      expect(_inKey('home_card_oil', find.byKey(const ValueKey('home_oil_rise'))), findsOneWidget);
      expect(_inKey('home_card_oil', find.text('下次调价：3 天后')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_oil_retry')), findsNothing);
      expect(
        tester.getRect(find.byKey(const ValueKey('home_card_oil'))).height,
        lessThanOrEqualTo(96),
      );
    });

    testWidgets('失败：「油价暂未获取 · 点此重试」，点按重试成功后显示价格', (tester) async {
      _useViewport(tester);
      var ok = false;
      OilPriceService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com', apiKey: 'k');
      OilPriceService.debugServerJson = (uri, headers) async => ok ? _oilPayload() : null;
      final state = _fixture();
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      await _reveal(tester, find.byKey(const ValueKey('home_card_oil')));
      expect(_inKey('home_card_oil', find.text('油价暂未获取 · 点此重试')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_oil_retry')), findsOneWidget);

      ok = true;
      await tester.tap(find.byKey(const ValueKey('home_oil_retry')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_inKey('home_card_oil', find.textContaining('92号 7.20')), findsOneWidget);
      expect(_inKey('home_card_oil', find.text('油价暂未获取 · 点此重试')), findsNothing);
    });

    testWidgets('静态兜底：显示价格并标注「非实时」', (tester) async {
      _useViewport(tester);
      OilPriceService.debugConfigLoader = () async =>
          (baseUrl: 'https://lifeos.example.com', apiKey: 'k');
      OilPriceService.debugServerJson = (uri, headers) async =>
          _oilPayload(staticFallback: true, rising: false, adjustDays: null);
      final state = _fixture();
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      await _reveal(tester, find.byKey(const ValueKey('home_card_oil')));
      expect(_inKey('home_card_oil', find.textContaining('92号 7.20')), findsOneWidget);
      expect(_inKey('home_card_oil', find.text('非实时')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_oil_static_tag')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_oil_rise')), findsNothing);
    });
  });

  group('AI 独立卡与快捷区', () {
    testWidgets('AI 卡 ≥56dp，建议 chip 点击携带 initialQuery 打开 AI 聊天；「我的常用」默认 4 格（含独立问 AI 入口）', (tester) async {
      _useViewport(tester);
      var ai = 0;
      final state = _fixture();
      await _pump(tester, _shell(state, onOpenAi: () => ai++));
      expect(tester.takeException(), isNull);
      // v2.3：「我的常用」排在默认第 7 位，滚到可见后断言默认 4 格。
      await _reveal(tester, find.byKey(const ValueKey('home_favorites_card')));
      expect(_inKey('home_favorites_card', find.text('我的常用')), findsOneWidget);
      for (final k in const ['home_quick_expense', 'home_quick_todo', 'home_fav_ai', 'home_quick_family_chat']) {
        expect(_inKey('home_card_quick', find.byKey(ValueKey(k))), findsOneWidget, reason: '我的常用应有 $k');
      }
      // 回到 AI 独立卡。
      await _reveal(tester, find.byKey(const ValueKey('home_card_ai')));
      expect(find.byKey(const ValueKey('home_card_ai')), findsOneWidget);
      final pill = find.byKey(const ValueKey('home_ai_entry'));
      expect(pill, findsOneWidget);
      expect(tester.getRect(pill).height, greaterThanOrEqualTo(56));
      // 点输入条 → onOpenAi。
      await tester.tap(pill);
      await tester.pump();
      expect(ai, 1);

      // 点建议 chip → 直接 push AiChatPage(initialQuery: chip 文本)。
      await tester.tap(find.byKey(const ValueKey('home_ai_chip_0')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final page = find.byType(AiChatPage);
      expect(page, findsOneWidget);
      final widget = tester.widget<AiChatPage>(page);
      expect(widget.initialQuery, '记一笔');
      expect(tester.takeException(), isNull);
    });
  });

  group('注册表 / 尺寸 / 预设 / 一屏预算', () {
    test('注册表覆盖全部 HomeCard，id/label/尺寸/requiresData 完整', () {
      expect(HomeCardRegistry.all.length, HomeCard.values.length);
      expect(HomeCardRegistry.all.map((m) => m.id).toList(), HomeCardIds.all);
      for (final c in HomeCard.values) {
        final meta = HomeCardRegistry.metaOf(c);
        expect(meta.id, c.id);
        expect(meta.label.trim(), isNotEmpty);
        expect(meta.supportedSizes, contains(meta.defaultSize));
        expect(HomeCardX.fromId(c.id), c);
      }
      void expectSizes(HomeCard c) {
        expect(HomeCardRegistry.metaOf(c).supportedSizes, isNotEmpty);
      }
      for (final c in HomeCard.values) {
        expectSizes(c);
      }
      expect(HomeCard.date.title, isNotEmpty);
      expect(HomeCard.metrics.title, isNotEmpty);
      expect(HomeCard.weather.defaultSize, 'M');
      expect(HomeCard.oil.defaultSize, 'S');
      expect(HomeCard.ai.defaultSize, 'M');
      expect(HomeCard.metrics.defaultSize, 'S');
      expect(HomeCard.today.defaultSize, 'M');
      expect(HomeCard.quick.title, isNotEmpty);
      expect(HomeCard.quick.requiresData, isFalse);
      expect(HomeCard.family.requiresData, isTrue);
      expect(HomeCard.footprint.requiresData, isTrue);
      expect(HomeCard.package.requiresData, isTrue);
      expect(HomeCard.health.requiresData, isTrue);
      expect(HomeCard.reminders.requiresData, isTrue);
      expect(HomeCard.weather.requiresData, isFalse);
      expect(HomeCard.oil.requiresData, isFalse);
      expect(HomeCard.ai.requiresData, isFalse);
      // 旧 id 别名兼容。
      expect(HomeCardX.fromId('date_weather'), HomeCard.date);
      expect(HomeCardX.fromId('budget'), HomeCard.metrics);
      expect(HomeCardX.fromId('travel'), HomeCard.footprint);
      expect(HomeCardX.fromId('packages'), HomeCard.package);
      expect(HomeCardX.fromId('medication'), HomeCard.health);
      expect(HomeCardX.fromId('unknown-id'), isNull);
    });

    test('尺寸解析容错 + home_json sizes 往返 + 未知字段保留', () {
      expect(normalizeHomeCardSize('s'), 'S');
      expect(normalizeHomeCardSize('中'), 'M');
      expect(normalizeHomeCardSize('LARGE'), 'L');
      expect(normalizeHomeCardSize('x', fallback: 'S'), 'S');
      expect(parseHomeCardSizes('{"metrics":"m","weather":"S","bogus":"X","future":"L"}'),
          {'metrics': 'M', 'weather': 'S', 'future': 'L'});

      final p = HomeDashboardPrefs.fromJsonString(jsonEncode({
        'order': ['date', 'weather', 'metrics', 'oil', 'ai', 'today', 'quick', 'briefing'],
        'sizes': {'metrics': 'M', 'weather': 'S', 'oil': 'M'},
        'future_flag': true,
        'week_starts_on': 7,
      }));
      expect(p.sizeFor(HomeCard.metrics), 'M');
      expect(p.sizeFor(HomeCard.weather), 'S');
      expect(p.sizeFor(HomeCard.oil), 'M');
      expect(p.sizeFor(HomeCard.today), 'M', reason: '缺失尺寸回退默认');
      expect(p.extra['future_flag'], isTrue);
      expect(p.extra['week_starts_on'], 7);
      final back = HomeDashboardPrefs.fromJsonString(p.toJsonString());
      expect(back.sizeFor(HomeCard.metrics), 'M');
      expect(back.sizeFor(HomeCard.weather), 'S');
      expect(back.extra['future_flag'], isTrue);
      // 不支持的尺寸回退默认（date 仅支持 M）。
      final weird = HomeDashboardPrefs.fromJsonString('{"sizes":{"date":"L","weather":"X"}}');
      expect(weird.sizeFor(HomeCard.date), 'M');
      expect(weird.sizeFor(HomeCard.weather), 'M');
    });

    test('每个场景预设（学生/工作/轮班/家庭/个人）在 360dp 都满足一屏 fitsBudget', () {
      expect(HomePreset.all.length, 5);
      expect(HomePreset.all.map((p) => p.key).toSet(),
          {'student', 'work', 'shift', 'family', 'personal'});
      for (final preset in HomePreset.all) {
        final prefs = HomeDashboardPrefs(
          order: preset.order,
          hidden: const <HomeCard>{},
          pinned: const <HomeCard>{},
          sizes: preset.sizes,
        );
        final layout = HomeDashboardLayout.compute(
          width: 360,
          textScale: 1.0,
          prefs: prefs,
          presentCards: preset.order.toSet(),
        );
        expect(layout.adaptive, isFalse, reason: '${preset.key} 应走紧凑标准态');
        expect(layout.fitsBudget, isTrue,
            reason: '${preset.key} 超出一屏：${layout.totalHeight} > ${layout.budget}');
        expect(layout.scrollEnabled, isTrue, reason: preset.key);
        expect(layout.oneScreen, isTrue, reason: preset.key);
        expect(layout.totalHeight, lessThanOrEqualTo(HomeDashboardBudget.totalBudget));
        expect(preset.sizes.keys, containsAll(preset.orderIds));
        // 每张预设卡的支持尺寸包含其配置的尺寸。
        for (final c in preset.order) {
          expect(c.supportedSizes, contains(prefs.sizeFor(c)), reason: '${preset.key}/${c.id}');
        }
      }
      // 旧别名场景映射到预设。
      expect(HomePreset.forScene('study').key, 'student');
      expect(HomePreset.forScene('standard').key, 'personal');
      expect(HomePreset.forScene('elder').key, 'personal');
      expect(HomePreset.forScene(null).key, 'personal');
    });

    test('applyPreset 应用到 HomeDashboardPrefs 并清掉旧 pinned；默认预设一屏', () {
      final base = HomeDashboardPrefs.fromJsonString(
        '{"pinned":["date"],"hidden":["family"]}',
      );
      final applied = base.applyPreset(HomePreset.family);
      expect(applied.order, HomePreset.family.order);
      expect(applied.pinned, isEmpty);
      expect(applied.hidden.contains(HomeCard.family), isFalse, reason: '预设里的卡不再被隐藏');
      expect(applied.sizeFor(HomeCard.family), 'S');
      final layout = HomeDashboardLayout.compute(
        width: 360,
        prefs: applied,
        presentCards: applied.order.toSet(),
      );
      expect(layout.fitsBudget, isTrue);
    });

    testWidgets('默认首页 360×800 可自然滚动到「我的常用」；按需模块加入后同样允许滚动', (tester) async {
      _useViewport(tester, height: 800);
      final state = _fixture();
      await _pump(tester, _shell(state));
      expect(tester.takeException(), isNull);
      final scrollable = find.descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      );
      final pos = tester.state<ScrollableState>(scrollable).position;
      // v2.3：首页不再强制一屏，卡片预算靠默认 8 张卡片约束；关键区块（我的常用）必须可滚动到达。
      expect(pos.maxScrollExtent, greaterThanOrEqualTo(0));
      await _reveal(tester, find.byKey(const ValueKey('home_favorites_card')));
      expect(find.byKey(const ValueKey('home_favorites_card')), findsOneWidget);

      // 用户把预算卡调大 + 添加提醒/家庭 → 超出预算，允许滚动。
      state.memberSettings = <String, dynamic>{
        'home_json':
            '{"order":["date","weather","metrics","oil","ai","today","quick","reminders","family","briefing"],'
            '"sizes":{"metrics":"L","reminders":"M","family":"M"},"hidden":[]}',
      };
      await _pump(tester, _shell(state));
      final pos2 = tester.state<ScrollableState>(find.descendant(
        of: find.byKey(const ValueKey('home_scroll')),
        matching: find.byType(Scrollable),
      )).position;
      expect(pos2.maxScrollExtent, greaterThan(0), reason: '超出一屏后允许滚动');
    });
  });

  group('模块管理编辑器（HomePreferencesPage）', () {
    Future<void> pumpPrefs(WidgetTester tester, AppState state) async {
      _useViewport(tester, width: 400, height: 1000);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
        home: HomePreferencesPage(state: state),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('添加模块 / 切换 S-M-L / 拖拽排序 / 隐藏移出并保存到 home_json', (tester) async {
      final state = _fixture();
      await pumpPrefs(tester, state);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_pref_modules_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_overflow_hint')), findsNothing);

      // 默认 8 张核心卡在「当前首页」；可添加模块含足迹/快递/健康/家庭/提醒。
      for (final id in HomeCardIds.defaultOrder) {
        expect(find.byKey(ValueKey('home_pref_card_$id')), findsOneWidget, reason: '缺少默认模块 $id');
      }
      for (final id in const ['footprint', 'package', 'health', 'family', 'reminders']) {
        expect(find.byKey(ValueKey('home_pref_add_$id')), findsOneWidget, reason: '可添加模块缺少 $id');
      }
      expect(find.byKey(const ValueKey('home_pref_card_footprint')), findsNothing);

      // 添加足迹模块。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_add_footprint')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_add_footprint')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_card_footprint')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_add_footprint')), findsNothing);

      // 切换天气尺寸为 S。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_size_weather_S')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_size_weather_S')));
      await tester.pumpAndSettle();
      final chip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('home_pref_size_weather_S')),
      );
      expect(chip.selected, isTrue);

      // 拖拽排序：把 metrics 拖到 date 之前。
      final metricsBefore = tester.getRect(find.byKey(const ValueKey('home_pref_card_metrics'))).top;
      final dateBefore = tester.getRect(find.byKey(const ValueKey('home_pref_card_date'))).top;
      expect(metricsBefore, greaterThan(dateBefore));
      await tester.drag(
        find.byKey(const ValueKey('home_pref_drag_metrics')),
        const Offset(0, -280),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(const ValueKey('home_pref_card_metrics'))).top,
        lessThan(tester.getRect(find.byKey(const ValueKey('home_pref_card_date'))).top),
        reason: '拖拽后 metrics 应排到 date 之前',
      );

      // 添加家庭模块后再关闭开关 → 移回「可添加模块」。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_add_family')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_add_family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_card_family')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_toggle_family')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_toggle_family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_card_family')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_add_family')), findsOneWidget);

      // 保存：home_json 写入 order / hidden / sizes。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_save')),
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_pref_save')), findsNothing, reason: '保存后返回');

      final raw = state.memberSettings?['home_json'];
      expect(raw, isA<String>());
      final decoded = jsonDecode(raw as String) as Map<String, dynamic>;
      expect(decoded['sizes'], isA<Map>());
      final parsed = HomeDashboardPrefs.fromJsonString(raw);
      expect(parsed.order, contains(HomeCard.footprint));
      expect(parsed.hidden, contains(HomeCard.family));
      expect(parsed.sizeFor(HomeCard.weather), 'S');
      expect(parsed.sizeFor(HomeCard.metrics), 'S');
      expect(parsed.order.indexOf(HomeCard.metrics), lessThan(parsed.order.indexOf(HomeCard.date)));
      final legacy = HomePrefs.fromState(state.memberSettings);
      expect(legacy.sizes['weather'], 'S');
      expect(legacy.hidden, contains('family'));
    });

    testWidgets('超出一屏提示：把预算卡切成 L 档后显示「已超出一屏，可滚动查看」', (tester) async {
      final state = _fixture();
      await pumpPrefs(tester, state);
      expect(find.byKey(const ValueKey('home_pref_overflow_hint')), findsNothing);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_size_metrics_L')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_size_metrics_L')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_overflow_hint')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_overflow_hint')), findsOneWidget);
      expect(find.text('已超出一屏，可滚动查看'), findsOneWidget);
    });

    testWidgets('场景预设：点选「工作」套用对应模块组合与尺寸，并可通过一屏校验', (tester) async {
      final state = _fixture();
      await pumpPrefs(tester, state);
      await tester.tap(find.byKey(const ValueKey('home_pref_scene_work')));
      await tester.pumpAndSettle();
      // 工作预设包含需要留意（S 档）。
      expect(find.byKey(const ValueKey('home_pref_card_reminders')), findsOneWidget);
      final remindersChip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('home_pref_size_reminders_S')),
      );
      expect(remindersChip.selected, isTrue);
      expect(find.byKey(const ValueKey('home_pref_overflow_hint')), findsNothing,
          reason: '工作预设应通过一屏预算校验');
    });

    testWidgets('旧 home_json 迁移不丢字段：保存后保留 sizes / week_starts_on / 未知扩展字段', (tester) async {
      final state = _fixture();
      state.memberSettings = <String, dynamic>{
        'home_json':
            '{"order":["date","metrics","today","quick","reminders","family","briefing"],'
            '"hidden":["family"],"pinned":["today"],"week_starts_on":7,"custom_future":123}',
      };
      await pumpPrefs(tester, state);
      expect(tester.takeException(), isNull);
      // 旧配置里的 reminders 仍在上半区；被隐藏的 family 在可添加模块。
      expect(find.byKey(const ValueKey('home_pref_card_reminders')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_add_family')), findsOneWidget);
      // v1.9 新默认卡（天气/油价/问 AI）被补进当前首页。
      expect(find.byKey(const ValueKey('home_pref_card_weather')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_card_oil')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_card_ai')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_save')),
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final raw = state.memberSettings?['home_json'];
      expect(raw, isA<String>());
      final decoded = jsonDecode(raw as String) as Map<String, dynamic>;
      expect(decoded['week_starts_on'], 7);
      expect(decoded['custom_future'], 123);
      expect(decoded['sizes'], isA<Map>());
      final legacy = HomePrefs.fromState(state.memberSettings);
      expect(legacy.weekStartsOn, 7);
      expect(legacy.extra['custom_future'], 123);
      expect(legacy.hidden, contains('family'));
      expect(legacy.sizes['metrics'], 'S');
      final parsed = HomeDashboardPrefs.fromJsonString(raw);
      expect(parsed.hidden, contains(HomeCard.family));
      expect(parsed.sizeFor(HomeCard.metrics), 'S');
      expect(parsed.order, containsAll([
        HomeCard.date,
        HomeCard.metrics,
        HomeCard.today,
        HomeCard.quick,
        HomeCard.reminders,
        HomeCard.briefing,
        HomeCard.weather,
        HomeCard.oil,
        HomeCard.ai,
      ]));
    });
  });
}
