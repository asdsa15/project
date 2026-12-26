// v1.7 persona-app：我的页新入口 + 「首页与共享偏好」页交互 / 保存 / 兼容迁移测试。
//
// v1.8 profile-slim：我的页彻底瘦身后，原入口（首页与共享偏好 / 本周视图 / 主题配色）
// 移入「外观与首页」二级页；本测试仅更新导航步骤与「一级页不再承载业务工具」的断言，
// 其余对偏好页交互 / 保存 / 迁移的断言保持不变。
//
// 覆盖：
//  - 「我的页」仅 3 个区块（名片 + 4 行核心设置 + 3 行系统与数据），内联表单与业务工具不再出现；
//  - 「外观与首页」二级页保留「首页与共享偏好」「本周视图」入口与主题配色区块；
//  - 两个入口可进入对应页面；无参构造通过 AppStateRegistry 回退；
//  - 偏好页：默认值展示、已存偏好回显、交互（场景/字号/周起始日/密度/隐藏/排序/开关）
//    后保存写入 memberSettings['home_json']，并在返回 true 后由我的页提示；
//  - 旧场景（elder/standard）保存时迁移为 personal 且保留字号；
//  - 未找到当前成员时保存给出提示且不关闭页面；
//  - 窄屏 + 大字号下滚动到底不溢出。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/home_preferences_page.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/settings/settings_ui.dart';
import 'package:lifeos_app/pages/week_view_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/home_prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Map<String, dynamic> _member = {
  'id': 'm1',
  'name': '阿澈',
  'role': 'member',
};

const _defaultCards = <String>[
  'date',
  'weather',
  'metrics',
  'oil',
  'ai',
  'today',
  'quick',
  'briefing',
];
const _optionalCards = <String>[
  'reminders',
  'family',
  'footprint',
  'package',
  'health',
];

Switch _moduleSwitch(WidgetTester tester, String key) =>
    tester.widget<Switch>(find.byKey(ValueKey(key)));

void _useView(WidgetTester tester, Size size, {double textScale = 1.0}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

Future<AppState> _pumpProfile(
  WidgetTester tester, {
  Map<String, dynamic>? memberSettings,
  String sceneMode = 'student',
  double fontScale = 1.0,
  Map<String, dynamic>? member = _member,
}) async {
  SharedPreferences.setMockInitialValues({});
  final state = AppState();
  state.apiKey = '';
  state.currentMember = member == null ? null : Map<String, dynamic>.from(member);
  state.sceneMode = sceneMode;
  state.fontScale = fontScale;
  if (memberSettings != null) {
    state.memberSettings = Map<String, dynamic>.from(memberSettings);
  }
  await tester.pumpWidget(MaterialApp(home: ProfilePage(state: state)));
  await tester.pumpAndSettle();
  return state;
}

Future<void> _openPrefs(WidgetTester tester) async {
  await _openAppearance(tester);
  await tester.tap(find.byKey(const ValueKey('profile_home_prefs_entry')));
  await tester.pumpAndSettle();
}

/// v1.8：从「我的」一级页进入「外观与首页」二级页。
Future<void> _openAppearance(WidgetTester tester) async {
  final row = find.byKey(const ValueKey('profile_v18_appearance_row'));
  await tester.ensureVisible(row);
  await tester.pumpAndSettle();
  await tester.tap(row);
  await tester.pumpAndSettle();
}

ChoiceChip _chip(WidgetTester tester, String key) =>
    tester.widget<ChoiceChip>(find.byKey(ValueKey(key)));

SwitchListTile _switch(WidgetTester tester, String key) =>
    tester.widget<SwitchListTile>(find.byKey(ValueKey(key)));

double _dy(WidgetTester tester, String key) =>
    tester.getTopLeft(find.byKey(ValueKey(key))).dy;

void main() {
  group('我的页 v1.7 入口', () {
    testWidgets('v2.3：一级页 5 个区块（个人工具 + 家庭协作与计划）；首页、外观与 AI 入口移入二级页，业务工具不再出现', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);

      // 一级页只有 5 个卡片区块：个人名片卡、个人工具卡（v2.3 H2，1 行）、
      // 家庭协作与计划（1 行）、4 行核心设置、3 行系统与数据。
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_core_section')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_system_section')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_personal_tools_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_personal_tools_entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_family_plan_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_family_plan_entry')), findsOneWidget);
      expect(find.text('家庭协作与计划'), findsOneWidget);
      expect(find.byType(Card), findsNWidgets(5));
      expect(find.text('个人工具'), findsOneWidget);
      for (final key in const [
        'profile_personal_tools_entry',
        'profile_family_plan_entry',
        'profile_v18_appearance_row',
        'profile_v18_privacy_row',
        'profile_v18_ai_row',
        'profile_v18_reminder_row',
        'profile_v18_backup_row',
        'profile_v18_connection_row',
        'profile_v18_diagnostics_row',
      ]) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '一级页应有入口行 $key');
      }
      expect(find.byType(SettingsRow), findsNWidgets(9));
      // 家庭协作入口位于个人工具之后、核心个人设置之前。
      expect(
        _dy(tester, 'profile_personal_tools_card'),
        lessThan(_dy(tester, 'profile_family_plan_card')),
      );
      expect(
        _dy(tester, 'profile_family_plan_card'),
        lessThan(_dy(tester, 'profile_v18_core_section')),
      );
      // 内联长表单与业务工具不再出现在「我的」一级页（由二级页 / 全局侧栏与首页全部功能承载）。
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(ListTile), findsNothing);
      for (final title in const [
        'AI 个人周报（仅本人可见）',
        'AI 助手设置',
        'AI 人设与记忆',
        '趋势与预算',
        '健康数据',
        '主题配色与场景模式',
        '首页与共享偏好',
        '本周视图',
        '显示厨房',
        '管理员 · 成员与密钥分管',
        'Server Base URL',
      ]) {
        expect(find.text(title), findsNothing, reason: '「$title」已移出我的页一级');
      }
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsNothing);
      expect(find.byKey(const ValueKey('profile_persona_entry')), findsNothing);
      expect(find.byKey(const ValueKey('profile_health_entry')), findsNothing);

      // 进入「外观与首页」二级页：v1.7 的首页与共享偏好 / 本周视图入口仍在，且位于主题区块之上。
      await _openAppearance(tester);
      expect(find.text('外观与首页'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_home_prefs_entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_week_view_entry')), findsOneWidget);
      expect(find.text('首页与共享偏好'), findsOneWidget);
      expect(find.text('本周视图'), findsOneWidget);
      final cardY = _dy(tester, 'profile_v17_home_card');
      expect(find.text('主题配色与场景模式'), findsOneWidget);
      expect(tester.getTopLeft(find.text('主题配色与场景模式')).dy, greaterThan(cardY));

      // 返回一级页，再进入「AI 助手与记忆」二级页：人设入口保留。
      Navigator.of(tester.element(find.byKey(const ValueKey('profile_home_prefs_entry')))).pop();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('profile_v18_ai_row')));
      await tester.pumpAndSettle();
      expect(find.text('AI 助手设置'), findsOneWidget);
      expect(find.text('AI 人设与记忆'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_persona_entry')), findsOneWidget);
    });

    testWidgets('v1.8：v1.7 新工具与健康 / 趋势 / 周报等业务入口已移出我的页一级', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);

      // 这些业务工具由全局侧栏与首页「全部功能」承载，不再堆在「我的」一级页；
      // 旧 key 不再保留在一级页，防止页面重新膨胀。
      const tools = <String, String>{
        'homework': 'lib/pages/homework_page.dart',
        'shift': 'lib/pages/shift_page.dart',
        'handoffs': 'lib/pages/handoffs_page.dart',
        'reconcile': 'lib/pages/reconcile_page.dart',
        'fixed_costs': 'lib/pages/fixed_costs_page.dart',
      };
      for (final key in tools.keys) {
        expect(
          find.byKey(ValueKey('profile_v17_tool_$key')),
          findsNothing,
          reason: '$key 已移出我的页一级',
        );
      }
      for (final key in const [
        'profile_v17_tools_card',
        'profile_health_entry',
      ]) {
        expect(find.byKey(ValueKey(key)), findsNothing, reason: '$key 已移出我的页一级');
      }
    });

    testWidgets('点击「首页与共享偏好」进入偏好页，保存返回后我的页提示已保存', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester);
      await _openPrefs(tester);

      expect(find.text('首页与共享偏好'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_save')), findsOneWidget);
      expect(find.text('阿澈'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();

      // 返回到我的页（入口卡片重新可见），并提示已保存。
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(find.text('首页与共享偏好已保存'), findsOneWidget);
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.order, _defaultCards, reason: '迁移只补默认预设卡，按需卡不自动进 order');
      expect(saved.hidden, _optionalCards.toSet(),
          reason: '按需模块默认不在首页，保存在可添加区');
      expect(saved.density, HomePrefs.densityCompact);
      expect(saved.weekStartsOn, 1);
      expect(saved.shareNewTripsByDefault, isTrue);
      expect(saved.showFamilyOnHome, isTrue);
      expect(saved.notifyFamily, isTrue);
      expect(state.memberSettings?['home_json'], isA<String>());
    });

    testWidgets('点击「本周视图」进入一周视图', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);

      await _openAppearance(tester);
      await tester.tap(find.byKey(const ValueKey('profile_week_view_entry')));
      await tester.pumpAndSettle();

      expect(find.text('本周视图'), findsOneWidget);
      expect(find.byKey(const ValueKey('week_view_prev')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_view_next')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_view_today')), findsOneWidget);
      expect(find.byKey(const ValueKey('week_view_stats')), findsOneWidget);
    });

    testWidgets('无参构造 HomePreferencesPage / WeekViewPage 通过 AppStateRegistry 回退', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);

      await _openAppearance(tester);
      final ctx = tester.element(find.byKey(const ValueKey('profile_home_prefs_entry')));
      Navigator.of(ctx).push(
        MaterialPageRoute<bool>(builder: (_) => HomePreferencesPage()),
      );
      await tester.pumpAndSettle();
      expect(find.text('阿澈'), findsOneWidget);
      expect(find.textContaining('角色：成员'), findsOneWidget);
      Navigator.of(tester.element(find.byKey(const ValueKey('home_pref_save')))).pop();
      await tester.pumpAndSettle();

      final ctx2 = tester.element(find.byKey(const ValueKey('profile_week_view_entry')));
      Navigator.of(ctx2).push(
        MaterialPageRoute<void>(builder: (_) => WeekViewPage()),
      );
      await tester.pumpAndSettle();
      expect(find.text('本周视图'), findsOneWidget);
      expect(find.textContaining('周一起始'), findsWidgets);
      expect(find.byKey(const ValueKey('week_view_range')), findsOneWidget);
    });
  });

  group('首页与共享偏好页', () {
    testWidgets('默认值展示：成员只读、场景/字号/周起始日/密度/开关/卡片顺序', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);
      await _openPrefs(tester);

      // 显示名 / 角色只读展示。
      expect(tester.widget<Text>(find.byKey(const ValueKey('home_pref_display_name'))).data, '阿澈');
      expect(find.textContaining('角色：成员'), findsOneWidget);
      expect(find.textContaining('显示名与角色由家庭管理员维护'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_member_card')), findsOneWidget);

      // 场景与字号。
      expect(_chip(tester, 'home_pref_scene_student').selected, isTrue);
      for (final k in const ['work', 'shift', 'family', 'personal']) {
        expect(_chip(tester, 'home_pref_scene_$k').selected, isFalse, reason: k);
      }
      expect(_chip(tester, 'home_pref_font_1.0').selected, isTrue);
      expect(find.text('标准 100%'), findsOneWidget);
      expect(find.text('大号 115%'), findsOneWidget);
      expect(find.text('当前 100% · 保存后全局生效'), findsOneWidget);

      // 本周起始日：默认周一。
      final weekSeg = tester.widget<SegmentedButton<int>>(
        find.byKey(const ValueKey('home_pref_week_start')),
      );
      expect(weekSeg.selected, {1});
      expect(find.text('周一'), findsOneWidget);
      expect(find.text('周日'), findsOneWidget);

      // 密度：默认紧凑。
      final densitySeg = tester.widget<SegmentedButton<String>>(
        find.byKey(const ValueKey('home_pref_density')),
      );
      expect(densitySeg.selected, {HomePrefs.densityCompact});
      expect(find.text('紧凑'), findsOneWidget);
      expect(find.text('舒适'), findsOneWidget);

      // 默认一屏核心卡全部可见且按默认顺序；按需模块位于「可添加模块」。
      for (var i = 0; i < _defaultCards.length; i++) {
        expect(find.byKey(ValueKey('home_pref_card_${_defaultCards[i]}')), findsOneWidget);
        expect(find.byKey(ValueKey('home_pref_toggle_${_defaultCards[i]}')), findsOneWidget);
        if (i > 0) {
          expect(_dy(tester, 'home_pref_card_${_defaultCards[i]}'),
              greaterThan(_dy(tester, 'home_pref_card_${_defaultCards[i - 1]}')));
        }
      }
      for (final id in _optionalCards) {
        expect(find.byKey(ValueKey('home_pref_card_$id')), findsNothing,
            reason: '$id 为按需模块，默认不在首页');
        expect(find.byKey(ValueKey('home_pref_add_$id')), findsOneWidget,
            reason: '$id 应在可添加模块区');
      }
      for (final id in _defaultCards) {
        expect(find.byKey(ValueKey('home_pref_add_$id')), findsNothing);
      }
      final quickToggle = _moduleSwitch(tester, 'home_pref_toggle_quick');
      expect(quickToggle.onChanged, isNull, reason: '快捷动作始终显示，不可隐藏');
      // H8/H10：快捷动作与非按需卡（常驻卡）统一标注「始终显示」；
      // 按需卡默认未标明的沿用旧行为「有内容时显示」。
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home_pref_card_quick')),
          matching: find.text('始终显示'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home_pref_card_weather')),
          matching: find.text('始终显示'),
        ),
        findsOneWidget,
        reason: '常驻卡（天气）展示规则与首页一致为始终显示',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home_pref_card_date')),
          matching: find.text('始终显示'),
        ),
        findsOneWidget,
      );
      for (final sz in const ['S', 'M', 'L']) {
        expect(find.byKey(ValueKey('home_pref_size_oil_$sz')), findsOneWidget);
      }
      // 「日期与问候」固定 M 档：明确标注「固定尺寸」，不显示 S/M/L 胶囊。
      expect(find.text('固定尺寸'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_size_date_M')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_size_date_S')), findsNothing);

      // 三项共享开关默认全部开启。
      expect(_switch(tester, 'home_pref_switch_share').value, isTrue);
      expect(_switch(tester, 'home_pref_switch_family').value, isTrue);
      expect(_switch(tester, 'home_pref_switch_notify').value, isTrue);
    });

    testWidgets('回显已保存的 home_json：顺序/隐藏/固定/密度/周起始日/开关', (tester) async {
      _useView(tester, const Size(500, 4200));
      const stored = HomePrefs(
        order: ['today', 'date'],
        hidden: {'family', 'quick'},
        pinned: {'metrics'},
        density: HomePrefs.densityComfortable,
        weekStartsOn: 7,
        shareNewTripsByDefault: false,
        showFamilyOnHome: false,
        notifyFamily: false,
      );
      final state = await _pumpProfile(
        tester,
        sceneMode: 'work',
        fontScale: 1.15,
        memberSettings: {'home_json': stored.toJsonString()},
      );
      await _openPrefs(tester);

      expect(state.sceneMode, 'work');
      expect(_chip(tester, 'home_pref_scene_work').selected, isTrue);
      expect(_chip(tester, 'home_pref_scene_student').selected, isFalse);
      expect(_chip(tester, 'home_pref_font_1.15').selected, isTrue);

      final weekSeg = tester.widget<SegmentedButton<int>>(
        find.byKey(const ValueKey('home_pref_week_start')),
      );
      expect(weekSeg.selected, {7});
      final densitySeg = tester.widget<SegmentedButton<String>>(
        find.byKey(const ValueKey('home_pref_density')),
      );
      expect(densitySeg.selected, {HomePrefs.densityComfortable});

      expect(_switch(tester, 'home_pref_switch_share').value, isFalse);
      expect(_switch(tester, 'home_pref_switch_family').value, isFalse);
      expect(_switch(tester, 'home_pref_switch_notify').value, isFalse);

      // 自定义顺序优先：today 在 date 之前，其余按默认补齐在后。
      expect(_dy(tester, 'home_pref_card_today'), lessThan(_dy(tester, 'home_pref_card_date')));
      expect(_dy(tester, 'home_pref_card_date'), lessThan(_dy(tester, 'home_pref_card_metrics')));

      // 隐藏项：family 已隐藏；且隐私开关「在首页显示家庭共享动态」关闭（family=false）：
      // H8/H10 新规则——家庭动态关闭时不可选，不暗改隐私，给出原因与显式开启入口。
      // quick 即使存了 hidden 也始终显示（不可隐藏、不显示开关）。
      expect(find.byKey(const ValueKey('home_pref_card_family')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_add_family')), findsNothing,
          reason: '家庭动态关闭时不可添加，不暗改隐私');
      expect(find.byKey(const ValueKey('home_pref_family_off')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_family_enable')), findsOneWidget);
      // 显式开启（用户点「去开启」）后才可添加；只是改开关，不是自动恢复卡片。
      await tester.tap(find.byKey(const ValueKey('home_pref_family_enable')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_family_off')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_add_family')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_card_family')), findsNothing,
          reason: '开启隐私开关不会把被隐藏的家庭动态自动恢复');
      // 手动添加默认「始终显示」。
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('home_pref_add_family')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('home_pref_add_family')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('home_pref_card_family')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('home_pref_card_family')),
          matching: find.text('始终显示'),
        ),
        findsOneWidget,
        reason: 'H8：手动添加的按需卡默认始终显示',
      );
      expect(find.byKey(const ValueKey('home_pref_auto_family')), findsOneWidget);
      final quickMode = find.descendant(
        of: find.byKey(const ValueKey('home_pref_card_quick')),
        matching: find.text('始终显示'),
      );
      expect(quickMode, findsOneWidget, reason: 'quick 即使存了 hidden 也始终显示');
      final quickToggle = _moduleSwitch(tester, 'home_pref_toggle_quick');
      expect(quickToggle.onChanged, isNull);
      // pinned 配置不丢：保存后应保留。
      await tester.tap(find.byKey(const ValueKey('home_pref_appbar_save')));
      await tester.pumpAndSettle();
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.pinned, {'metrics'});
      expect(saved.showFamilyOnHome, isTrue, reason: '显式开启后保存家庭共享开关');
      expect(saved.hidden.contains('quick'), isFalse);
      expect(saved.hidden, isNot(contains('family')),
          reason: '用户显式开启并手动添加后，家庭动态不再处于隐藏集合');
    });

    testWidgets('交互后保存：写入 home_json，场景/字号沿用 saveMemberSettings，返回 true', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester);
      state.termStartDate = '2026-09-07';
      await _openPrefs(tester);

      // 场景 → 工作。
      await tester.tap(find.byKey(const ValueKey('home_pref_scene_work')));
      await tester.pump();
      // 字号 → 大号 115%。
      await tester.tap(find.byKey(const ValueKey('home_pref_font_1.15')));
      await tester.pump();
      // 本周起始日 → 周日。
      await tester.tap(find.text('周日'));
      await tester.pump();
      // 密度 → 舒适。
      await tester.tap(find.text('舒适'));
      await tester.pump();
      // 共享开关：关闭「分享我新建的内容」与「通知我」，保留「在我的首页显示家庭共享动态」。
      await tester.tap(find.byKey(const ValueKey('home_pref_switch_share')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('home_pref_switch_notify')));
      await tester.pump();
      // 隐藏「今日油价」并切尺寸：metrics → M 档。
      await tester.tap(find.byKey(const ValueKey('home_pref_toggle_oil')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('home_pref_size_metrics_M')));
      await tester.pumpAndSettle();

      // 保存前状态未变（仅 UI 暂存）。
      expect(state.sceneMode, 'student');
      expect(state.fontScale, 1.0);
      expect(state.memberSettings?['home_json'], isNull);

      // 保存前界面反映交互结果。
      expect(_switch(tester, 'home_pref_switch_share').value, isFalse);
      expect(_switch(tester, 'home_pref_switch_family').value, isTrue);
      expect(_switch(tester, 'home_pref_switch_notify').value, isFalse);
      expect(find.byKey(const ValueKey('home_pref_card_oil')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_add_oil')), findsOneWidget);
      expect(_chip(tester, 'home_pref_scene_work').selected, isTrue);
      expect(_chip(tester, 'home_pref_font_1.15').selected, isTrue);
      expect(
        tester.widget<SegmentedButton<int>>(find.byKey(const ValueKey('home_pref_week_start'))).selected,
        {7},
      );
      expect(
        tester.widget<SegmentedButton<String>>(find.byKey(const ValueKey('home_pref_density'))).selected,
        {HomePrefs.densityComfortable},
      );

      final save = find.byKey(const ValueKey('home_pref_save'));
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();

      // 场景 / 字号沿用现有 saveMemberSettings。
      expect(state.sceneMode, 'work');
      expect(state.fontScale, 1.15);
      expect(state.termStartDate, '2026-09-07', reason: '不传 nextTermStartDate，学期起始日不应被改动');
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('scene_mode'), 'work');
      expect(sp.getDouble('font_scale'), 1.15);

      // 首页偏好写入 memberSettings['home_json']。
      final raw = state.memberSettings?['home_json'];
      expect(raw, isA<String>());
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.density, HomePrefs.densityComfortable);
      expect(saved.weekStartsOn, 7);
      expect(saved.shareNewTripsByDefault, isFalse);
      expect(saved.showFamilyOnHome, isTrue);
      expect(saved.notifyFamily, isFalse);
      expect(saved.hidden, containsAll(<String>['oil', 'family', 'footprint', 'package', 'health']));
      expect(saved.hidden.contains('quick'), isFalse, reason: '快捷动作不可隐藏');
      expect(saved.order.toSet(), <String>{..._defaultCards, 'reminders'});
      expect(saved.sizes['metrics'], 'M');
      expect(saved.pinned, isEmpty);
      // 落盘 JSON 与内存模型一致，可往返（含 sizes）。
      final roundtrip = HomePrefs.fromJsonString(raw as String);
      expect(roundtrip.order, saved.order);
      expect(roundtrip.hidden, saved.hidden);
      expect(roundtrip.sizes, saved.sizes);

      // 返回 true：回到我的页并提示已保存。
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(find.text('首页与共享偏好已保存'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_save')), findsNothing);
    });

    testWidgets('模块尺寸/显隐切换：可切 S/M/L，隐藏后进入可添加模块并可一键加回', (tester) async {
      _useView(tester, const Size(500, 4200));
      await _pumpProfile(tester);
      await _openPrefs(tester);

      expect(find.byKey(const ValueKey('home_pref_reorder_list')), findsOneWidget);
      for (final id in _defaultCards) {
        expect(find.byKey(ValueKey('home_pref_drag_$id')), findsOneWidget,
            reason: '$id 应有拖拽手柄');
      }

      // 切尺寸：油价卡默认 S，点 M 后选中 M。
      expect(_chip(tester, 'home_pref_size_oil_S').selected, isTrue);
      await tester.tap(find.byKey(const ValueKey('home_pref_size_oil_M')));
      await tester.pump();
      expect(_chip(tester, 'home_pref_size_oil_M').selected, isTrue);
      expect(_chip(tester, 'home_pref_size_oil_S').selected, isFalse);

      // 隐藏 oil 再恢复显示（移出当前首页 → 出现在可添加模块 → 点击加回）。
      await tester.tap(find.byKey(const ValueKey('home_pref_toggle_oil')));
      await tester.pump();
      expect(find.byKey(const ValueKey('home_pref_card_oil')), findsNothing);
      expect(find.byKey(const ValueKey('home_pref_add_oil')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_pref_add_oil')));
      await tester.pump();
      expect(find.byKey(const ValueKey('home_pref_card_oil')), findsOneWidget);
      expect(_moduleSwitch(tester, 'home_pref_toggle_oil').value, isTrue);
      // 尺寸偏好保留（M）。
      expect(_chip(tester, 'home_pref_size_oil_M').selected, isTrue);
    });

    testWidgets('旧「长辈」场景保存时迁移为 personal 且保留原字号 1.22', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester, sceneMode: 'elder', fontScale: 1.22);
      await _openPrefs(tester);

      expect(_chip(tester, 'home_pref_scene_personal').selected, isTrue);
      for (final k in const ['student', 'work', 'shift', 'family']) {
        expect(_chip(tester, 'home_pref_scene_$k').selected, isFalse, reason: k);
      }
      expect(find.byKey(const ValueKey('home_pref_font_1.22')), findsOneWidget);
      expect(_chip(tester, 'home_pref_font_1.22').selected, isTrue);
      expect(find.text('当前 122%'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();

      expect(state.sceneMode, 'personal');
      expect(state.fontScale, 1.22);
      expect(state.fontScale, closeTo(1.22, 1e-9));
      final sp = await SharedPreferences.getInstance();
      expect(sp.getString('scene_mode'), 'personal');
      expect(sp.getDouble('font_scale'), closeTo(1.22, 1e-9));
      expect(find.text('首页与共享偏好已保存'), findsOneWidget);
    });

    testWidgets('旧「标准」场景保存时迁移为 personal，字号保持 1.0', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester, sceneMode: 'standard', fontScale: 1.0);
      await _openPrefs(tester);

      expect(_chip(tester, 'home_pref_scene_personal').selected, isTrue);
      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();

      expect(state.sceneMode, 'personal');
      expect(state.fontScale, 1.0);
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.order, _defaultCards);
      expect(saved.hidden, _optionalCards.toSet());
    });

    testWidgets('未找到当前成员：显示占位，保存给出提示且不关闭页面、不写入 home_json', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester, member: null);
      await _openPrefs(tester);

      expect(tester.widget<Text>(find.byKey(const ValueKey('home_pref_display_name'))).data, '未登录成员');
      expect(find.textContaining('角色：未设置角色'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('home_pref_save')));
      await tester.pumpAndSettle();

      expect(find.text('尚未找到当前成员，无法保存偏好'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_pref_save')), findsOneWidget, reason: '保存失败不应关闭页面');
      expect(state.memberSettings?['home_json'], isNull);
    });

    testWidgets('AppBar 保存按钮同样生效并返回', (tester) async {
      _useView(tester, const Size(500, 4200));
      final state = await _pumpProfile(tester);
      await _openPrefs(tester);

      await tester.tap(find.byKey(const ValueKey('home_pref_scene_family')));
      await tester.pump();
      await tester.tap(find.text('周日'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('home_pref_appbar_save')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(find.text('首页与共享偏好已保存'), findsOneWidget);
      expect(state.sceneMode, 'family');
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.weekStartsOn, 7);
      expect(saved.order, contains('family'));
      expect(saved.order.take(6).toList(),
          ['date', 'weather', 'family', 'today', 'metrics', 'oil']);
      expect(saved.shareNewTripsByDefault, isTrue);
      expect(saved.showFamilyOnHome, isTrue);
      expect(saved.notifyFamily, isTrue);
      expect(saved.density, HomePrefs.densityCompact);
    });

    testWidgets('窄屏 320x640 + 字号 1.3 倍：偏好页可滚动到底并保存，不溢出', (tester) async {
      _useView(tester, const Size(320, 640), textScale: 1.3);
      final state = await _pumpProfile(tester);
      await _openPrefs(tester);
      expect(tester.takeException(), isNull);

      // 逐步滚到底部，确保各分区在窄屏 + 大字号下都能布局。
      final scrollable = find.byType(Scrollable).first;
      for (var i = 0; i < 30 && find.byKey(const ValueKey('home_pref_save')).hitTestable().evaluate().isEmpty; i++) {
        await tester.drag(scrollable, const Offset(0, -240));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '第 $i 次滚动后不应溢出');
      }
      final save = find.byKey(const ValueKey('home_pref_save'));
      await tester.scrollUntilVisible(save, 200, scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(save.hitTestable(), findsOneWidget);

      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(state.memberSettings?['home_json'], isA<String>());
      final saved2 = HomePrefs.fromState(state.memberSettings);
      expect(saved2.order, _defaultCards);
      expect(saved2.hidden, _optionalCards.toSet());
    });

    testWidgets('窄屏 320x640 回显脏 home_json 不崩溃（坏 JSON 回退默认）', (tester) async {
      _useView(tester, const Size(320, 640));
      final state = await _pumpProfile(tester, memberSettings: {'home_json': '{not json'});
      await _openPrefs(tester);

      expect(tester.takeException(), isNull);
      expect(_chip(tester, 'home_pref_scene_student').selected, isTrue);
      expect(find.byKey(const ValueKey('home_pref_font_1.0')), findsOneWidget);
      // 窄屏下卡片区与保存按钮在首屏之外：ListView 懒构建，先滚到对应控件再操作。
      final scrollable = find.byType(Scrollable).first;
      final addFamily = find.byKey(const ValueKey('home_pref_add_family'));
      await tester.scrollUntilVisible(addFamily, 200, scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(addFamily);
      await tester.pump();
      final save = find.byKey(const ValueKey('home_pref_save'));
      await tester.scrollUntilVisible(save, 200, scrollable: scrollable);
      await tester.pumpAndSettle();
      expect(save.hitTestable(), findsOneWidget);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final saved = HomePrefs.fromState(state.memberSettings);
      expect(saved.hidden.contains('family'), isFalse, reason: '加回家族动态后不再隐藏');
      expect(saved.hidden, contains('reminders'));
      expect(saved.density, HomePrefs.densityCompact);
      expect(saved.weekStartsOn, 1);
    });
  });
}
