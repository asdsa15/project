// v2.3 §10.1 首页编辑与模式无障碍验收：
//  - 农历第二行与「节日 → 节气 → 农历」优先级；首页显示当前模式；
//  - 编辑态尺寸文字 ≥14sp、触控目标 48dp、与首页共用实际可见卡预算、按需卡无数据标明；
//  - 旋转后可滚可拖、不重置个人排序；语音优先开关；场景预览与独立开关。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/settings/appearance_home_settings_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/home_a11y_prefs.dart';
import 'package:lifeos_app/services/oil_price_service.dart';
import 'package:lifeos_app/services/weather_service.dart';
import 'package:lifeos_app/utils/home_dashboard_model.dart';
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

AppState _state({String scene = 'personal', bool withMember = true}) {
  final s = AppState();
  s.sceneMode = scene;
  s.briefing = <String, dynamic>{
    'brief_date': '2026-12-21',
    'weather_tip': '晴转多云，10~16℃',
    'news_summary': <dynamic>[
      <String, dynamic>{'title': '测试热点', 'source': '测试'},
    ],
  };
  if (withMember) s.currentMember = <String, dynamic>{'id': 'm1', 'name': '小明'};
  s.todos = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 't1',
      'title': '今日待办',
      'is_completed': 0,
      'due_date': '2026-12-21',
      'created_at': '2026-12-21 08:00:00',
    },
  ];
  return s;
}

void _useViewport(WidgetTester tester, {double width = 360, double height = 900}) {
  tester.view.physicalSize = Size(width * 3, height * 3);
  tester.view.devicePixelRatio = 3.0;
  tester.view.padding = const FakeViewPadding(top: 24 * 3);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
  addTearDown(tester.view.reset);
}

Widget _shell(AppState state) {
  return MaterialApp(
    theme: ThemeData(useMaterial3: true, colorSchemeSeed: const Color(0xFF3A7BD5)),
    home: Scaffold(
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
    ),
  );
}

String _budgetText(WidgetTester tester) {
  final texts = tester
      .widgetList<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('home_edit_budget_bar')),
          matching: find.byType(Text),
        ),
      )
      .map((t) => t.data ?? '')
      .toList();
  return texts.firstWhere((t) => t.startsWith('已占用'), orElse: () => '');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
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
    await HomeA11yPrefs.instance.load();
  });

  tearDown(() {
    WeatherService.resetDebugHooks();
    WeatherService.instance.clearCache();
    OilPriceService.resetDebugHooks();
    OilPriceService.instance.clearCache();
  });

  group('农历第二行与当前模式', () {
    test('homeLunarLine 优先级：节日 → 节气 → 农历', () {
      final spring = homeLunarLine(DateTime(2026, 2, 17));
      expect(spring.startsWith('春节'), isTrue, reason: spring);
      expect(spring, contains('农历'));

      final term = homeLunarLine(DateTime(2026, 12, 22));
      expect(term.startsWith('冬至'), isTrue, reason: term);
      expect(term, contains('农历'));

      final normal = homeLunarLine(DateTime(2026, 12, 21));
      expect(normal.startsWith('农历'), isTrue, reason: normal);
      expect(normal, isNot(contains('春节')));
    });

    testWidgets('农历摘要跟随日期显示、不截断且字号 ≥14sp，并显示当前模式', (tester) async {
      _useViewport(tester);
      final state = _state(scene: 'work');
      await tester.pumpWidget(_shell(state));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final lunar = find.byKey(const ValueKey('home_lunar_date'));
      expect(lunar, findsOneWidget);
      final headerRect = tester.getRect(find.byKey(const ValueKey('home_card_date')));
      final lunarRect = tester.getRect(lunar);
      final dateText = find.text('${DateTime.now().month}月${DateTime.now().day}日');
      final dateRect = tester.getRect(dateText);
      // v2.3 新顶栏：日期 / 星期 / 农历在同一个 Wrap 里按阅读顺序排布——360dp 下农历紧随日期
      // 同一行右侧，更窄或大字时自动换到下一行；无论哪种都不得跑到日期上方或溢出顶栏。
      expect(lunarRect.top, greaterThanOrEqualTo(dateRect.top - 1),
          reason: '农历不得排到日期上方');
      final sameLineAfterDate = lunarRect.left >= dateRect.right - 1 &&
          (lunarRect.top - dateRect.top).abs() <= 12;
      final nextLineBelowDate = lunarRect.top >= dateRect.bottom - 2;
      expect(sameLineAfterDate || nextLineBelowDate, isTrue,
          reason: '农历应紧随日期之后（同行右侧或下一行）：date=$dateRect lunar=$lunarRect');
      expect(lunarRect.right, lessThanOrEqualTo(headerRect.right + 0.5),
          reason: '农历摘要不得横向溢出顶栏');
      final lunarText = tester.widget<Text>(
        find.descendant(of: lunar, matching: find.byType(Text)).first,
      );
      expect(lunarText.style?.fontSize, greaterThanOrEqualTo(14),
          reason: '农历摘要为可读信息，字号 ≥14sp');

      final chip = find.byKey(const ValueKey('home_scene_mode_chip'));
      expect(chip, findsOneWidget);
      expect(find.descendant(of: chip, matching: find.text('工作模式')), findsOneWidget);
      // v2.3：顶栏改为「日期 + 我的常用」多行结构（菜单/同步状态/全部功能胶囊 + 日期/农历 + 模式 + 搜索），
      // 360dp 下实测约 179dp；旧「<90dp 单行顶栏」合同已被新设计取代，这里防回归成无上限膨胀。
      expect(headerRect.height, greaterThan(60));
      expect(headerRect.height, lessThanOrEqualTo(220),
          reason: '新顶栏含胶囊与搜索行，仍保持紧凑（360dp 实测约 179dp）');
    });
  });

  group('首页编辑无障碍与预算一致性', () {
    testWidgets('尺寸文字 ≥14sp、关键触控目标 48dp、按需空卡按展示模式计入预算并标明', (tester) async {
      _useViewport(tester);
      final state = _state();
      // 个人排序进入编辑态后不得被重置。
      state.memberSettings = <String, dynamic>{
        'home_json': '{"order":["oil","date","weather","metrics","ai","today","quick","briefing"],"hidden":[]}',
      };
      await tester.pumpWidget(_shell(state));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_entry')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 不重置个人排序：油价仍排在日期之前。
      expect(
        tester.getRect(find.byKey(const ValueKey('home_edit_card_oil'))).top,
        lessThan(tester.getRect(find.byKey(const ValueKey('home_edit_card_date'))).top),
      );

      // 尺寸文字 ≥14sp。
      final sizeText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('home_edit_size_weather_M')),
          matching: find.byType(Text),
        ),
      );
      expect(sizeText.style?.fontSize, greaterThanOrEqualTo(14));
      final budgetText = tester.widget<Text>(
        find.descendant(
          of: find.byKey(const ValueKey('home_edit_budget_bar')),
          matching: find.byType(Text),
        ).first,
      );
      expect(budgetText.style?.fontSize, greaterThanOrEqualTo(14));

      // 触控目标 48dp。
      for (final key in const [
        'home_edit_drag_weather',
        'home_edit_resize_weather',
        'home_edit_remove_oil',
        'home_edit_size_weather_S',
        'home_edit_add_family',
      ]) {
        final size = tester.getSize(find.byKey(ValueKey(key)));
        expect(size.width, greaterThanOrEqualTo(48), reason: '$key width');
        expect(size.height, greaterThanOrEqualTo(48), reason: '$key height');
      }

      // H8/H10：按需卡（家庭动态）当前无数据，手动加入默认「始终显示」：
      // 空卡按实际占用计入一屏预算并标明已添加暂无数据，可显式改回「有内容时显示」。
      final before = _budgetText(tester);
      await tester.tap(find.byKey(const ValueKey('home_edit_add_family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_overflow_hint')), findsOneWidget,
          reason: '始终显示的空卡按实际占用计入预算，超出时提示可滚动');
      expect(_budgetText(tester), isNot(before),
          reason: '手动添加默认常驻，占用条随实际占用变化');
      final listScrollable = find
          .descendant(
            of: find.byKey(const ValueKey('home_edit_list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_card_family')),
        140,
        scrollable: listScrollable,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_nodata_family')), findsOneWidget);
      expect(find.textContaining('已添加'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_auto_family')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_edit_always_family')), findsNothing,
          reason: '手动加入后已是常驻模式');
      // 显式改回「有内容时显示」：自动模式的空卡不占空间、不报超屏；之后可再一键常驻。
      await tester.tap(find.byKey(const ValueKey('home_edit_auto_family')));
      await tester.pumpAndSettle();
      expect(_budgetText(tester), before, reason: '自动模式的空卡不占空间，占用回到加入前');
      expect(find.byKey(const ValueKey('home_edit_overflow_hint')), findsNothing);
      expect(find.byKey(const ValueKey('home_edit_always_family')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_edit_always_family')));
      await tester.pumpAndSettle();
      expect(_budgetText(tester), isNot(before), reason: '一键常驻后空卡重新按实际占用计入');
      expect(find.byKey(const ValueKey('home_edit_overflow_hint')), findsOneWidget);

      // 让「已加入「家庭动态」，点完成保存 · 撤销」浮条收起后再旋转：
      // 横屏 900×360 下编辑列表只有百余 dp 高，这条浮动 SnackBar 正好浮在列表中部并接管拖动手势
      // （root 日志里 50 次 drag 的 hit test 都落在 SnackBar 的 RenderPhysicalShape 上，列表纹丝不动）。
      // 自动收起依赖 ScaffoldMessenger 的计时（会受到无障碍/测试时钟等策略影响，前次 pump 4.3s 后仍在），
      // 这里直接走 HomeView 所用的同一个 messenger 的「收起当前提示」通道并等退场动画结束——
      // 等价于用户等到提示消失，随后断言提示确实已不在、编辑列表仍在。
      final snackMessenger = ScaffoldMessenger.of(
        tester.element(find.byKey(const ValueKey('home_edit_list'))),
      );
      snackMessenger.hideCurrentSnackBar();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_undo_add')), findsNothing,
          reason: '旋转前添加提示应已收起，不得盖住编辑列表');
      expect(find.byKey(const ValueKey('home_edit_snack')), findsNothing);
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);
      // 让编辑页自己的提示占位计时器（4s）走完，避免残留 pending timer。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);

      // 旋转（横屏）后仍可滚动、可拖拽，且不落盘、不丢排序。
      tester.view.physicalSize = const Size(900 * 3, 360 * 3);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('home_edit_list')), findsOneWidget);
      final rotatedScrollable = find
          .descendant(
            of: find.byKey(const ValueKey('home_edit_list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_drag_family')),
        120,
        scrollable: rotatedScrollable,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_drag_family')), findsOneWidget);
      expect(state.memberSettings?['home_json'], contains('"oil","date"'));
      tester.view.physicalSize = const Size(360 * 3, 900 * 3);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('按需卡有数据时计入预算并触发超屏提示', (tester) async {
      _useViewport(tester);
      final state = _state();
      final nowIso = DateTime.now().toUtc().toIso8601String();
      state.messages = <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'msg1',
          'owner_id': 'm2',
          'author_name': '妈妈',
          'content': '今晚吃饺子',
          'created_at': nowIso,
        },
      ];
      state.memberSettings = <String, dynamic>{
        'home_json': '{"order":["date","weather","metrics","oil","ai","today","quick","briefing"],"hidden":[]}',
      };
      await tester.pumpWidget(_shell(state));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_edit_entry')));
      await tester.pumpAndSettle();
      final before = _budgetText(tester);
      await tester.tap(find.byKey(const ValueKey('home_edit_add_family')));
      await tester.pumpAndSettle();
      expect(_budgetText(tester), isNot(before), reason: '有数据的按需卡应计入占用');
      final listScrollable = find
          .descendant(
            of: find.byKey(const ValueKey('home_edit_list')),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_edit_card_family')),
        140,
        scrollable: listScrollable,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_edit_nodata_family')), findsNothing);
    });
  });

  group('语音优先与场景预览', () {
    testWidgets('语音优先开关：首页快捷动作优先显示「说一句」并排第一', (tester) async {
      _useViewport(tester);
      final state = _state();
      await tester.pumpWidget(_shell(state));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_quick_voice')), findsNothing);

      await HomeA11yPrefs.instance.setVoiceFirst(true);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_quick_voice')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('home_quick_voice'))).left,
        lessThan(tester.getRect(find.byKey(const ValueKey('home_quick_expense'))).left),
        reason: '语音优先时入口排第一',
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(HomeA11yPrefs.kVoiceFirstKey), isTrue);

      await HomeA11yPrefs.instance.setVoiceFirst(false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_quick_voice')), findsNothing);
    });

    test('homeScenePreviewFor：模块 / 尺寸 / 快捷动作 / 提醒侧重齐全', () {
      final work = homeScenePreviewFor('work');
      expect(work.sceneKey, 'work');
      expect(work.label, '工作');
      expect(work.modules, isNotEmpty);
      expect(work.modules.any((m) => m.card == HomeCard.reminders), isTrue);
      expect(work.modules.every((m) => const ['S', 'M', 'L'].contains(m.size)), isTrue);
      expect(work.shortcuts, contains('记一笔'));
      expect(work.shortcuts, contains('看本周'));
      expect(work.reminderFocus, isNotEmpty);

      final legacy = homeScenePreviewFor('standard');
      expect(legacy.sceneKey, 'personal');
      expect(legacy.label, '个人');
    });

    testWidgets('场景预览对话框：取消不改状态，应用后才切换且保留字号', (tester) async {
      _useViewport(tester, width: 500, height: 1500);
      final state = _state(scene: 'personal');
      state.fontScale = 1.15;
      await tester.pumpWidget(MaterialApp(home: AppearanceHomeSettingsPage(state: state)));
      await tester.pumpAndSettle();

      final open = find.byKey(const ValueKey('scene_preview_open'));
      await tester.scrollUntilVisible(open, 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await tester.tap(open);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('scene_preview_dialog')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('scene_preview_pick_work')));
      await tester.pumpAndSettle();
      final modules = tester.widget<Text>(find.byKey(const ValueKey('scene_preview_modules'))).data ?? '';
      expect(modules, contains('本月预算'));
      expect(modules, contains('('));
      final shortcuts = tester.widget<Text>(find.byKey(const ValueKey('scene_preview_shortcuts'))).data ?? '';
      expect(shortcuts, contains('看本周'));
      final reminders = tester.widget<Text>(find.byKey(const ValueKey('scene_preview_reminders'))).data ?? '';
      expect(reminders, contains('提醒'));

      // 取消：不改场景与字号。
      await tester.tap(find.byKey(const ValueKey('scene_preview_cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('scene_preview_dialog')), findsNothing);
      expect(state.sceneMode, 'personal');
      expect(state.fontScale, closeTo(1.15, 0.001));

      // 再开 → 选家庭 → 应用。
      await tester.tap(open);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('scene_preview_pick_family')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('scene_preview_apply')));
      await tester.pumpAndSettle();
      expect(state.sceneMode, 'family');
      expect(state.fontScale, closeTo(1.15, 0.001), reason: '手动切换场景不改独立字号配置');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('scene_mode'), 'family');
      expect(tester.takeException(), isNull);
    });

    testWidgets('长辈大字 / 语音优先 / 一键联系分别为独立开关，旧场景显示迁移说明', (tester) async {
      _useViewport(tester, width: 500, height: 1500);
      final state = _state(scene: 'elder');
      state.apiKey = '';
      state.fontScale = 1.22;
      await tester.pumpWidget(MaterialApp(home: AppearanceHomeSettingsPage(state: state)));
      await tester.pumpAndSettle();

      // 旧「长辈大字模式」显示为个人场景 + 迁移说明，字号保留。
      final personalChip = tester.widget<ChoiceChip>(
        find.byKey(const ValueKey('profile_v18_scene_personal')),
      );
      expect(personalChip.selected, isTrue);
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('profile_v18_scene_legacy_note')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byKey(const ValueKey('profile_v18_scene_legacy_note')), findsOneWidget);

      final bigFont = find.byKey(const ValueKey('elder_big_font_switch'));
      await tester.scrollUntilVisible(bigFont, 220, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(bigFont).value, isTrue);
      await tester.tap(bigFont);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.0, 0.001));
      await tester.tap(bigFont);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.22, 0.001));

      final voice = find.byKey(const ValueKey('home_voice_first_switch'));
      await tester.scrollUntilVisible(voice, 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(voice).value, isFalse);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      expect(HomeA11yPrefs.instance.voiceFirst, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(HomeA11yPrefs.kVoiceFirstKey), isTrue);
      await tester.tap(voice);
      await tester.pumpAndSettle();
      expect(HomeA11yPrefs.instance.voiceFirst, isFalse);

      final contacts = find.byKey(const ValueKey('elder_contacts_switch'));
      await tester.scrollUntilVisible(contacts, 200, scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(contacts).value, isTrue);
      await tester.tap(contacts);
      await tester.pumpAndSettle();
      expect(HomeA11yPrefs.instance.oneTapContacts, isFalse);
      expect(prefs.getBool(HomeA11yPrefs.kOneTapContactsKey), isFalse);
      await tester.tap(contacts);
      await tester.pumpAndSettle();
      expect(HomeA11yPrefs.instance.oneTapContacts, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
