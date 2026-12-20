// 首页一屏紧凑布局的回归冒烟测试。
//
// 用 360×800（1080×2400 @3x）的测试视口 + 仿 Main shell 的 Scaffold（状态栏 24dp、
// 底部 NavigationBar 66dp）真实渲染 HomeView，验证：
//  1. 学生模式标准字号：有数据（实时天气成功、油价、3 条重点、待核账/待取件/家庭/预算）
//     时一屏放下不滚动、无 overflow，且所有入口都在底部导航之上；
//  2. 空数据 / 天气失败回退：不溢出且仍不滚动；
//  3. 课表胶囊只在学生模式出现，standard / elder 不出现任何课表信息；点击胶囊进课表页；
//  4. 长辈模式大字体：内容自然增高并可滚动，不溢出、不裁剪入口；
//  5. 油价可展开/收起，快捷「记一笔 / 添重点」回调与 AI 示例问题胶囊保留。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/schedule_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/widgets/common/common.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:lifeos_app/widgets/oil_price_card.dart';

// ---------------------------------------------------------------------------
// 假的 Open-Meteo：让 HomeView 在测试里也能拿到「实时天气成功」的渲染分支
// ---------------------------------------------------------------------------

class _FakeHeaders implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeResponse implements HttpClientResponse {
  _FakeResponse(this.statusCode, this.body);

  @override
  final int statusCode;
  final String body;

  Stream<List<int>> get _stream => Stream<List<int>>.value(utf8.encode(body));

  @override
  Stream<T> transform<T>(StreamTransformer<List<int>, T> streamTransformer) =>
      _stream.transform(streamTransformer);

  @override
  Future<E> drain<E>([E? futureValue]) async => futureValue as E;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRequest implements HttpClientRequest {
  _FakeRequest(this.url);

  final Uri url;

  @override
  final HttpHeaders headers = _FakeHeaders();

  @override
  Future<HttpClientResponse> close() async {
    if (url.host.startsWith('geocoding')) {
      return _FakeResponse(
        200,
        jsonEncode({
          'results': [
            {
              'name': '北京',
              'latitude': 39.9042,
              'longitude': 116.4074,
              'admin1': '北京',
            },
          ],
        }),
      );
    }
    return _FakeResponse(
      200,
      jsonEncode({
        'current': {
          'temperature_2m': 12.4,
          'relative_humidity_2m': 46,
          'apparent_temperature': 10.8,
          'is_day': 1,
          'weather_code': 1,
          'wind_speed_10m': 9.6,
          'wind_direction_10m': 45,
        },
        'daily': {
          'temperature_2m_max': [16.2],
          'temperature_2m_min': [5.8],
        },
      }),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _FakeRequest(url);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// 离线客户端：getUrl 直接抛 SocketException，模拟断网/接口不可达（天气回退分支）。
class _OfflineHttpClient implements HttpClient {
  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('offline (test)');

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

// ---------------------------------------------------------------------------
// 测试数据与外壳
// ---------------------------------------------------------------------------

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

AppState _fixtureState({String scene = 'student'}) {
  final s = AppState();
  s.sceneMode = scene;
  final now = DateTime.now();
  final today = _day(now);
  s.termStartDate = today; // 今天即第 1 周，保证课程周次判定稳定
  s.currentMember = {'id': 'm1', 'name': '小明'};

  s.briefing = {
    'brief_date': today,
    'weather_tip': '多云转晴，10~16℃，早晚偏凉，出门记得加件外套。',
    'news_summary': [
      {'title': '央行发布最新利率决议，市场预期明年一季度降息，机构解读来了', 'source': '财联社'},
      {'title': '全国多地迎来大范围降温，部分地区降温超过 10℃', 'source': '央视新闻'},
      {'title': '第三条热点新闻标题用于测试未读数角标显示', 'source': '新华社'},
    ],
    'oil_price': {
      'region': '北京',
      'unit': '元/升',
      'items': [
        {'label': '92号汽油', 'price': 7.66},
        {'label': '95号汽油', 'price': 8.18},
        {'label': '0号柴油', 'price': 7.28},
      ],
    },
  };

  s.todos = [
    {
      'id': 't1',
      'title': '完成首页一屏布局改造并自查，确认 360×800 不滚动',
      'is_completed': 0,
      'is_top_focus': 1,
      'due_date': today,
      'created_at': '$today 08:00:00',
    },
    {
      'id': 't2',
      'title': '给妈妈打个电话',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': _day(now.subtract(const Duration(days: 2))),
      'created_at': '$today 07:00:00',
    },
    {
      'id': 't3',
      'title': '周末采购清单（不应出现在今日重点）',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': _day(now.add(const Duration(days: 3))),
      'created_at': '$today 06:00:00',
    },
    {
      'id': 't4',
      'title': '已完成的任务不应出现',
      'is_completed': 1,
      'is_top_focus': 1,
      'due_date': today,
      'created_at': '$today 05:00:00',
    },
    {
      'id': 't5',
      'title': '第三条到期任务应显示（最多三条）',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': today,
      'created_at': '$today 04:00:00',
    },
    {
      'id': 't6',
      'title': '第四条到期任务不应显示（最多三条）',
      'is_completed': 0,
      'is_top_focus': 0,
      'due_date': today,
      'created_at': '$today 03:00:00',
    },
  ];

  final nowIso = now.toUtc().toIso8601String();
  s.transactions = [
    {
      'id': 'x1',
      'type': 'expense',
      'amount': 25.0,
      'category': '餐饮',
      'note': '午饭',
      'confirm_status': 'confirmed',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x2',
      'type': 'expense',
      'amount': 18.0,
      'category': '餐饮',
      'note': '咖啡',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
    {
      'id': 'x3',
      'type': 'expense',
      'amount': 8.0,
      'category': '交通',
      'note': '地铁',
      'confirm_status': 'pending',
      'occurred_at': nowIso,
      'owner_id': 'm1',
    },
  ];
  s.packages = [
    {'id': 'p1', 'carrier': '顺丰', 'pickup_code': 'A-12', 'status': 'pending'},
    {'id': 'p2', 'carrier': '中通', 'pickup_code': 'B-07', 'status': 'pending'},
  ];
  s.budgets = [
    {
      'id': 'b1',
      'month': s.currentMonthKey,
      'category': '总预算',
      'amount': 3000.0,
    },
  ];
  s.familyMembers = [
    {'id': 'm1', 'name': '我', 'role': '本人'},
    {'id': 'm2', 'name': '妈妈', 'role': '家人'},
  ];
  return s;
}

class _Harness extends StatefulWidget {
  const _Harness({
    required this.state,
    this.textScale = 1.0,
    this.onQuickExpense,
    this.onQuickTodo,
    this.onOpenDrawer,
  });

  final AppState state;
  final double textScale;
  final VoidCallback? onQuickExpense;
  final VoidCallback? onQuickTodo;
  final VoidCallback? onOpenDrawer;

  @override
  State<_Harness> createState() => _HarnessState();
}

/// 仿 Main shell：Scaffold + NavigationBar(66dp) 包着 HomeView；textScaler 模拟全局字号。
class _HarnessState extends State<_Harness> {
  @override
  Widget build(BuildContext context) {
    return MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(widget.textScale)),
      child: Scaffold(
        body: HomeView(
          state: widget.state,
          onPickRegion: () {},
          onQuickExpense: widget.onQuickExpense ?? () {},
          onQuickTodo: widget.onQuickTodo ?? () {},
          onAddMetric: () async {},
          onRefresh: () async {},
          onOpenSettings: () {},
          onOpenFamily: () {},
          onOpenDrawer: widget.onOpenDrawer ?? () {},
        ),
        bottomNavigationBar: NavigationBar(
          height: 66,
          selectedIndex: 0,
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.today_outlined),
              label: '今日',
            ),
            NavigationDestination(
              icon: Icon(Icons.checklist_rounded),
              label: '行动记账',
            ),
            NavigationDestination(
              icon: Icon(Icons.family_restroom),
              label: '家庭',
            ),
            NavigationDestination(
              icon: Icon(Icons.person_outline),
              label: '我的',
            ),
          ],
        ),
      ),
    );
  }
}

Widget _shell(
  AppState state, {
  double textScale = 1.0,
  VoidCallback? onQuickExpense,
  VoidCallback? onQuickTodo,
  VoidCallback? onOpenDrawer,
  Key? key,
}) {
  return MaterialApp(
    key: key,
    theme: ThemeData(
      useMaterial3: true,
      colorSchemeSeed: const Color(0xFF3A7BD5),
    ),
    home: _Harness(
      state: state,
      textScale: textScale,
      onQuickExpense: onQuickExpense,
      onQuickTodo: onQuickTodo,
      onOpenDrawer: onOpenDrawer,
    ),
  );
}

void _usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 3.0;
  // 状态栏 24dp；Main shell 有 NavigationBar，body 的 bottom padding 被移除。
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

ScrollPosition _homeScroll(WidgetTester tester) {
  final scrollable = find.byWidgetPredicate(
    (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
  );
  expect(scrollable, findsOneWidget);
  return tester.state<ScrollableState>(scrollable).position;
}

Future<void> _pumpWithWeather(WidgetTester tester, Widget shell) async {
  await HttpOverrides.runZoned(() async {
    await tester.pumpWidget(shell);
    await tester.pumpAndSettle();
  }, createHttpClient: (_) => _FakeHttpClient());
}

Future<void> _pumpOffline(WidgetTester tester, Widget shell) async {
  await HttpOverrides.runZoned(() async {
    await tester.pumpWidget(shell);
    await tester.pumpAndSettle();
  }, createHttpClient: (_) => _OfflineHttpClient());
}

void main() {
  setUp(() {
    WeatherService.instance.clearCache();
    addTearDown(WeatherService.instance.clearCache);
  });

  testWidgets('360×800 学生模式（实时天气成功 + 有数据）一屏放下、无溢出、无滚动', (tester) async {
    _usePhoneViewport(tester);
    final state = _fixtureState();
    await _pumpWithWeather(tester, _shell(state));

    expect(tester.takeException(), isNull);
    // 实时天气成功分支已渲染（不是加载/回退）；更新时间与来源等次要信息
    // 已从首页卡片移到天气详情弹层，首页不再显示 Open-Meteo 角标。
    expect(find.textContaining('Open-Meteo'), findsNothing);
    expect(find.textContaining('正在获取实时天气'), findsNothing);
    expect(find.text('12°'), findsOneWidget);

    // 底部留白让给今日重点：最多放 3 条符合「置顶/逾期/今日到期」的未完成待办
    //（排序：置顶 t1 → 逾期 t2 → 今日到期且创建更晚的 t5；第 4 条 t6 不显示）。
    expect(find.textContaining('完成首页一屏布局改造并自查'), findsOneWidget);
    expect(find.text('给妈妈打个电话'), findsOneWidget);
    expect(find.text('逾期 2 天'), findsOneWidget);
    expect(find.textContaining('周末采购清单'), findsNothing);
    expect(find.textContaining('已完成的任务不应出现'), findsNothing);
    expect(find.textContaining('第三条到期任务应显示'), findsOneWidget);
    expect(find.textContaining('第四条到期任务不应显示'), findsNothing);
    // 旧的大课表卡 / 下一件事卡不再出现。
    expect(find.text('下一件事'), findsNothing);
    expect(find.text('接下来'), findsNothing);
    // 学生模式显示课表胶囊（本用例未配课程 → 今日无课）。
    expect(find.text('今日无课'), findsOneWidget);

    // 所有入口都在。
    for (final label in const [
      '今日重点',
      '油价',
      '记一笔',
      '添重点',
      '课表',
      '全部功能',
      '今日 AI 简报',
      '3 条新',
      '待核账',
      '2笔',
      '待取件',
      '2件',
      '家庭',
      '2人',
      '预算',
      '全部功能与工具',
    ]) {
      // 「家庭」同时是底部导航标签，所以只在 HomeView 子树内找，避免把外壳算进来。
      expect(
        find.descendant(of: find.byType(HomeView), matching: find.text(label)),
        findsOneWidget,
        reason: '缺少入口文案：$label',
      );
    }
    expect(find.text('问问 AI：这个月钱花哪了？'), findsOneWidget);
    expect(find.text('今天有什么值得看的新闻？'), findsOneWidget);
    expect(find.text('这个月我的钱花哪了？'), findsOneWidget);
    expect(find.text('帮我记一笔：午饭 25 元'), findsOneWidget);

    // 根滚动视图与内容 Column 的实测位置（用于断言不被底部导航遮挡）。
    final root = find.byType(SingleChildScrollView).first;
    final column = find
        .descendant(of: root, matching: find.byType(Column))
        .first;
    final pos = _homeScroll(tester);

    // 一屏放下：默认 360×800 学生模式标准字号无需滚动。
    expect(pos.maxScrollExtent, 0.0, reason: '默认学生模式不应需要滚动');
    // 全部功能行完整落在底部导航之上，不被遮挡。
    final navTop = tester.getRect(find.byType(NavigationBar)).top;
    final lastRect = tester.getRect(find.text('全部功能与工具'));
    expect(lastRect.bottom, lessThanOrEqualTo(navTop));
    // 底部留白 12dp 也在导航之上。
    final columnRect = tester.getRect(column);
    expect(columnRect.bottom, lessThanOrEqualTo(navTop - 12 + 0.01));
    // 顶部不与状态栏重叠。
    expect(
      tester.getRect(find.byIcon(Icons.refresh_rounded)).top,
      greaterThanOrEqualTo(24.0),
    );
  });

  testWidgets('空数据 + 天气失败回退：仍有全部入口、不溢出、不滚动', (tester) async {
    _usePhoneViewport(tester);
    final state = AppState();
    state.termStartDate = _day(DateTime.now());
    var addTapped = 0;
    await _pumpOffline(tester, _shell(state, onQuickTodo: () => addTapped++));
    expect(tester.takeException(), isNull);

    // 天气失败：没有「· Open-Meteo」实况来源行（回退文案本身提到 Open-Meteo
    // 不可达，所以按带分隔符的来源角标断言），回退文字与重试入口仍在。
    expect(find.textContaining('· Open-Meteo'), findsNothing);
    expect(find.textContaining('天气暂时拿不到'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    // 空态重点：统一 AppEmptyState（图标 + 一句话 + 主按钮「添一条」），
    // 不再出现指向不存在按钮的「点右上角 +」引导文案。
    final emptyState = find.byType(AppEmptyState);
    expect(emptyState, findsOneWidget);
    expect(
      find.descendant(
        of: emptyState,
        matching: find.textContaining('今天没有到期的重点'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: emptyState, matching: find.text('添一条')),
      findsOneWidget,
    );
    expect(find.textContaining('右上角'), findsNothing);
    // 空态摘要项仍显示、数值 0 / 未设置不再写「已清」「—」「未设置」这类无信息文案，
    // 但四项入口仍然保留。
    for (final label in const ['待核账', '待取件', '家庭', '预算']) {
      // 外壳 NavigationBar 也有「家庭」标签，所以限定在 HomeView 内查找。
      expect(
        find.descendant(of: find.byType(HomeView), matching: find.text(label)),
        findsOneWidget,
        reason: '缺少摘要项 $label',
      );
    }
    expect(find.text('已清'), findsNothing);
    expect(find.text('—'), findsNothing);
    expect(find.text('未设置'), findsNothing);
    expect(find.text('0笔'), findsOneWidget);
    expect(find.text('0件'), findsOneWidget);
    expect(find.text('0人'), findsOneWidget);
    expect(find.text('设预算'), findsOneWidget);
    // 零值摘要被弱化配色但仍然可点（InkWell.onTap 不为空）。
    for (final label in const ['待核账', '待取件', '家庭', '预算']) {
      final tile = find.ancestor(
        of: find.descendant(
          of: find.byType(HomeView),
          matching: find.text(label),
        ),
        matching: find.byType(InkWell),
      );
      expect(tile, findsWidgets, reason: '$label 应保留可点入口');
      expect(
        tester.widget<InkWell>(tile.first).onTap,
        isNotNull,
        reason: '$label 零值仍可点',
      );
    }
    // 油价未配置提示。
    expect(find.text('连接服务器后显示本地油价'), findsOneWidget);
    expect(find.text('未生成'), findsOneWidget);
    // 只有一行「全部功能与工具」入口（不是旧的 2×2 大卡片），四宫格里另有「全部功能」。
    expect(find.text('全部功能与工具'), findsOneWidget);
    expect(find.text('全部功能'), findsOneWidget);
    expect(find.text('今日无课'), findsOneWidget);

    // 空态主按钮「添一条」复用首页已有的添重点回调。
    await tester.tap(
      find.descendant(of: emptyState, matching: find.text('添一条')),
    );
    await tester.pump();
    expect(addTapped, 1);

    expect(_homeScroll(tester).maxScrollExtent, 0.0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('课表胶囊只在学生模式出现；点胶囊进入课表页；其他模式无课表信息', (tester) async {
    _usePhoneViewport(tester);

    // standard / elder：即使今天有课，也完全不显示任何课表信息。
    for (final scene in const ['standard', 'elder']) {
      final s = _fixtureState(scene: scene);
      s.courses = [
        {
          'id': 'c1',
          'name': '高等数学',
          'weekday': DateTime.now().weekday,
          'start_period': 1,
          'end_period': 2,
          'start_week': 1,
          'end_week': 20,
          'parity': 'all',
        },
      ];
      expect(s.courses.isNotEmpty, isTrue);
      await _pumpWithWeather(tester, _shell(s, key: ValueKey('scene-$scene')));
      expect(tester.takeException(), isNull);
      expect(find.text('今日重点'), findsOneWidget);
      expect(
        find.textContaining('高等数学'),
        findsNothing,
        reason: '$scene 不应显示课程',
      );
      expect(find.text('今日无课'), findsNothing, reason: '$scene 不应显示课表空态');
      expect(find.textContaining('下一节'), findsNothing);
      expect(find.textContaining('上课中'), findsNothing);
      expect(find.byType(SchedulePage), findsNothing);
      if (scene == 'standard') {
        // 标准模式标准字号同样一屏放下。
        expect(_homeScroll(tester).maxScrollExtent, 0.0);
      }
    }

    // student：今天有课 → 显示课程小胶囊，点它进 SchedulePage。
    final s = _fixtureState(scene: 'student');
    s.courses = [
      {
        'id': 'c1',
        'name': '高等数学',
        'weekday': DateTime.now().weekday,
        'start_period': 12,
        'end_period': 12,
        'start_week': 1,
        'end_week': 20,
        'parity': 'all',
      },
    ];
    await _pumpWithWeather(
      tester,
      _shell(s, key: const ValueKey('student-course')),
    );
    expect(tester.takeException(), isNull);
    final hasCourseToday = s.todayCourses.isNotEmpty;
    Finder pill;
    if (hasCourseToday) {
      pill = find.textContaining('高等数学');
      expect(pill, findsOneWidget);
      final label = tester.widget<Text>(pill).data ?? '';
      expect(
        label,
        anyOf(startsWith('下一节 高等数学 '), startsWith('上课中 高等数学 ')),
        reason: '课表胶囊应为「下一节 课程 HH:mm」或「上课中 课程 至HH:mm」：$label',
      );
      expect(label.contains('今日无课'), isFalse);
    } else {
      // 正好落在法定节假日时今天无课，胶囊退化为「今日无课」。
      pill = find.text('今日无课');
      expect(pill, findsOneWidget);
    }
    expect(
      _homeScroll(tester).maxScrollExtent,
      0.0,
      reason: '有课时胶囊不应把首页撑到需要滚动',
    );

    await tester.tap(pill);
    await tester.pumpAndSettle();
    // 注意：SchedulePage 自己的课程行在 360dp 宽下本来就有 11px 横向溢出（creator 链是
    // SliverMultiBoxAdaptorElement → _ViewportElement，不在 HomeView 的滚动视图里），
    // 属于课表页既有问题、不在本次 home_view 改动范围；这里只取走它的异常，
    // 不断言课表页无溢出，HomeView 自身的无溢出由其它用例保证。
    tester.takeException();
    expect(find.byType(SchedulePage), findsOneWidget);
  });

  testWidgets('长辈模式 / 大字体：自然增高可滚动，不溢出、不丢入口', (tester) async {
    _usePhoneViewport(tester);
    for (final scale in const [1.3, 1.8, 2.4]) {
      final s = _fixtureState(scene: 'elder');
      await _pumpWithWeather(
        tester,
        _shell(s, textScale: scale, key: ValueKey('big-$scale')),
      );
      expect(
        tester.takeException(),
        isNull,
        reason: 'textScale=$scale 不应 overflow',
      );
      // 内容不被裁剪：所有入口仍在树内，靠滚动可达。
      for (final label in const ['今日重点', '记一笔', '今日 AI 简报', '待核账', '全部功能与工具']) {
        expect(
          find.text(label),
          findsOneWidget,
          reason: 'scale=$scale 缺少 $label',
        );
      }
      expect(find.textContaining('高等数学'), findsNothing);
      final pos = _homeScroll(tester);
      if (scale > 1.3) {
        expect(
          pos.maxScrollExtent,
          greaterThan(0.0),
          reason: 'scale=$scale 应通过滚动浏览而非硬塞一屏',
        );
        // 能滚到底部最后一行。
        await tester.drag(find.byType(HomeView), const Offset(0, -2000));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('全部功能与工具'), findsOneWidget);
        expect(pos.pixels, greaterThan(0.0));
        expect(pos.pixels, lessThanOrEqualTo(pos.maxScrollExtent + 0.01));
      }
    }
  });

  testWidgets('油价可展开/收起；快捷按钮回调与 AI 示例胶囊保留', (tester) async {
    _usePhoneViewport(tester);
    final s = _fixtureState();
    var expenseTaps = 0;
    var todoTaps = 0;
    await _pumpWithWeather(
      tester,
      _shell(
        s,
        onQuickExpense: () => expenseTaps++,
        onQuickTodo: () => todoTaps++,
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.byType(OilPriceCard), findsNothing, reason: '油价默认折叠');

    // 展开油价。
    await tester.tap(find.text('油价'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(OilPriceCard), findsOneWidget);
    expect(find.text('收起'), findsOneWidget);
    // 展开后内容超过一屏时由滚动兜底（不溢出）。
    expect(_homeScroll(tester).maxScrollExtent, greaterThan(0.0));

    // 收起油价。
    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(OilPriceCard), findsNothing);
    expect(_homeScroll(tester).maxScrollExtent, 0.0);
    // 折叠行只保留 92 号单价 +「更多」；95 号/0 号只在展开后的卡片里出现。
    expect(find.text('展开'), findsNothing);
    expect(find.text('更多'), findsOneWidget);
    expect(find.textContaining('92号 7.66'), findsOneWidget);

    // 快捷动作回调。
    await tester.tap(find.text('记一笔'));
    await tester.pump();
    expect(expenseTaps, 1);
    await tester.tap(find.text('添重点'));
    await tester.pump();
    expect(todoTaps, 1);

    // AI 示例问题：3 个胶囊在一条可横向滚动的容器里。
    final chip = find.text('帮我记一笔：午饭 25 元');
    expect(chip, findsOneWidget);
    final horizontal = find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
    );
    expect(horizontal, findsOneWidget);
    expect(find.descendant(of: horizontal, matching: chip), findsOneWidget);
  });

  testWidgets('1080×2400 @2.75（392.7×872.7，状态栏 30dp）一屏不滚动；顶部留白 + 菜单位置正确、可打开侧边栏', (
    tester,
  ) async {
    // 常见 1080×2400 安卓机（dpr 2.75）：逻辑 392.7×872.7，状态栏约 30dp、底部手势条 16dp。
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.75;
    tester.view.padding = const FakeViewPadding(
      top: 30 * 2.75,
      bottom: 16 * 2.75,
    );
    tester.view.viewPadding = const FakeViewPadding(
      top: 30 * 2.75,
      bottom: 16 * 2.75,
    );
    addTearDown(tester.view.reset);

    // 必须在用例体内 dispose：addTearDown 晚于框架的 SemanticsHandle 泄漏检查。
    final semantics = tester.ensureSemantics();
    final state = _fixtureState();
    var menuTaps = 0;
    await _pumpWithWeather(
      tester,
      _shell(state, onOpenDrawer: () => menuTaps++),
    );
    expect(tester.takeException(), isNull);

    // 一屏放下全部模块，不依赖滚动。
    expect(
      _homeScroll(tester).maxScrollExtent,
      0.0,
      reason: '1080×2400@2.75 标准字号不应需要滚动',
    );
    final navTop = tester.getRect(find.byType(NavigationBar)).top;
    expect(
      tester.getRect(find.text('全部功能与工具')).bottom,
      lessThanOrEqualTo(navTop),
    );

    // 头部：菜单按钮在 Row 最左，40×40，Semantics 可直接找到，tooltip 为「打开菜单」。
    final menuButton = find.ancestor(
      of: find.byIcon(Icons.menu_rounded),
      matching: find.byType(IconButton),
    );
    expect(menuButton, findsOneWidget);
    final menuRect = tester.getRect(menuButton);
    expect(menuRect.width, 40.0);
    expect(menuRect.height, 40.0);
    expect(find.byTooltip('打开菜单'), findsOneWidget);
    expect(find.bySemanticsLabel('打开菜单'), findsOneWidget);

    // 顶部留白：状态栏 30dp 之下再留 10dp；菜单按钮、刷新按钮都不再贴状态栏。
    expect(menuRect.top, greaterThanOrEqualTo(40.0 - 0.01));
    final refreshRect = tester.getRect(find.byIcon(Icons.refresh_rounded));
    expect(refreshRect.top, greaterThanOrEqualTo(40.0 - 0.01));
    // 菜单与右侧刷新按钮仍保持头部的垂直居中，且菜单位于问候语左侧、间距 4dp。
    expect(
      (menuRect.center.dy - refreshRect.center.dy).abs(),
      lessThanOrEqualTo(1.0),
    );
    expect(menuRect.left, 14.0);
    final greetRect = tester.getRect(
      find.descendant(
        of: find.byType(HomeView),
        matching: find.textContaining('小明'),
      ),
    );
    expect(greetRect.left - menuRect.right, closeTo(4.0, 0.01));
    // 问候语、日期、地区 chip、刷新按钮都保留。
    expect(find.textContaining('月'), findsWidgets);
    // 语义开启后地区 chip 的 label 会与子文本合并，精确字符串匹配不到，用包含匹配。
    expect(
      find.bySemanticsLabel(RegExp('当前地区 北京')),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.refresh_rounded), findsOneWidget);

    // 点菜单按钮触发 onOpenDrawer（lead 已接到 Scaffold.openDrawer）。
    await tester.tap(menuButton);
    await tester.pump();
    expect(menuTaps, 1);
    expect(tester.takeException(), isNull);
    semantics.dispose();
  });

  testWidgets('320dp 小屏 + 长地区名/长称呼：头部不溢出，菜单入口与刷新按钮仍可见', (tester) async {
    tester.view.physicalSize = const Size(320 * 3, 800 * 3);
    tester.view.devicePixelRatio = 3.0;
    tester.view.padding = const FakeViewPadding(top: 24 * 3);
    tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
    addTearDown(tester.view.reset);

    final state = _fixtureState();
    state.currentMember = {'id': 'm1', 'name': '欧阳小明同学'};
    // 最长的自治州级展示名，模拟定位/手选后的极端长 label。
    state.region = const RegionOption(
      label: '克孜勒苏柯尔克孜自治州（新疆）',
      cityQuery: '克孜勒苏柯尔克孜自治州',
      province: '新疆',
      district: '',
    );
    await _pumpWithWeather(tester, _shell(state));
    expect(tester.takeException(), isNull, reason: '320dp 小屏头部不应 RenderFlex overflow');

    final menuRect = tester.getRect(
      find.ancestor(
        of: find.byIcon(Icons.menu_rounded),
        matching: find.byType(IconButton),
      ),
    );
    expect(menuRect.size, const Size(40, 40));
    // 菜单与刷新按钮都完整落在屏内，刷新按钮没有被挤出去。
    final refreshRect = tester.getRect(find.byIcon(Icons.refresh_rounded));
    expect(refreshRect.right, lessThanOrEqualTo(320.0));
    expect(
      find.descendant(
        of: find.byType(HomeView),
        matching: find.textContaining('欧阳小明同学'),
      ),
      findsOneWidget,
    );
  });
}
