// v2.0 场景自动推断（角色/情境拆分、自动切换、可撤销、学习、持久化）
// + 动态农历节气节假日接入 + 低风险自动确认开关 + 首页场景切换轻提示。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/settings/appearance_home_settings_page.dart';
import 'package:lifeos_app/pages/settings/reminder_autorecord_settings_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/scene_inference.dart';
import 'package:lifeos_app/utils/solar_terms.dart' as st;
import 'package:lifeos_app/widgets/home/home_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 固定「周一 10:30」（2026-12-21 为周一，非节假日）。
final DateTime _monday1030 = DateTime(2026, 12, 21, 10, 30);

/// 固定「周一 20:30」晚间。
final DateTime _monday2030 = DateTime(2026, 12, 21, 20, 30);

/// 学生数据：周一一门 3~4 节（10:00–11:40）课程 + 今日到期待办。
AppState _studentState({String scene = 'personal'}) {
  final state = AppState();
  state.sceneMode = scene;
  state.termStartDate = '2026-12-21';
  state.currentMember = {'id': 'm1', 'name': '小明'};
  state.courses = [
    {
      'id': 'c1',
      'owner_id': 'm1',
      'name': '高等数学',
      'weekday': 1,
      'start_period': 3,
      'end_period': 4,
      'start_week': 1,
      'end_week': 18,
      'parity': 'all',
    },
  ];
  state.todos = [
    {
      'id': 't1',
      'title': '交作业',
      'is_completed': 0,
      'due_date': '2026-12-21',
    },
  ];
  return state;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AppState 场景自动推断', () {
    test('refreshSceneContext 自动切换并生成 notice，且持久化 scene_mode/notice', () async {
      final state = _studentState(scene: 'personal');
      await state.refreshSceneContext(now: _monday1030);

      expect(state.inferredRole?.role, LifeRole.student);
      expect(state.inferredContext?.context, LifeContext.studyTime);
      expect(state.sceneMode, 'student');
      final notice = state.sceneSwitchNotice;
      expect(notice, isNotNull);
      expect(notice!.contextKey, 'study');
      expect(notice.contextLabel, '学习时段');
      expect(notice.fromScene, 'personal');
      expect(notice.toScene, 'student');
      expect(notice.reason, isNotEmpty);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('scene_mode'), 'student');
      expect(prefs.getString('scene_switch_notice_v1'), contains('"toScene":"student"'));
    });

    test('undoSceneSwitch 恢复原场景；同一情境连续两次撤销后不再自动切换', () async {
      final state = _studentState(scene: 'personal');
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'student');

      final prefs = await SharedPreferences.getInstance();
      // 第一次撤销：恢复 personal，记录 1 次撤销。
      expect(state.undoSceneSwitch(), isTrue);
      expect(state.sceneMode, 'personal');
      expect(state.sceneSwitchNotice, isNull);
      expect(state.scenePolicy.undoCounts['study'], 1);
      expect(state.scenePolicy.disabledContexts.contains('study'), isFalse);
      expect(prefs.getString('scene_mode'), 'personal');
      expect(prefs.getString('scene_switch_notice_v1'), isNull);

      // 第一次撤销后仍会再次自动切换；第二次撤销后该情境被禁用。
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'student');
      expect(state.undoSceneSwitch(), isTrue);
      expect(state.sceneMode, 'personal');
      expect(state.scenePolicy.undoCounts['study'], 2);
      expect(state.scenePolicy.disabledContexts.contains('study'), isTrue);

      // 被禁用后同一情境保持当前场景，不再生成提示。
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'personal');
      expect(state.sceneSwitchNotice, isNull);

      // 无提示时撤销返回 false。
      expect(state.undoSceneSwitch(), isFalse);
    });

    test('confirmSceneSwitch 清除提示并清零该情境撤销计数', () async {
      final state = _studentState(scene: 'personal');
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneSwitchNotice, isNotNull);

      // 先制造一次撤销记录，再切回并确认。
      state.undoSceneSwitch();
      expect(state.scenePolicy.undoCounts['study'], 1);
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneSwitchNotice, isNotNull);

      await state.confirmSceneSwitch();
      expect(state.sceneSwitchNotice, isNull);
      expect(state.scenePolicy.undoCounts.containsKey('study'), isFalse);
      expect(state.scenePolicy.disabledContexts.contains('study'), isFalse);
    });

    test('setSceneAuto(false) 只推断不改 sceneMode；重新开启后立即刷新', () async {
      final state = _studentState(scene: 'personal');
      // 先关闭：刷新只更新推断结果。
      await state.setSceneAuto(false);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('scene_auto'), isFalse);
      expect(state.sceneAuto, isFalse);

      await state.refreshSceneContext(now: _monday1030);
      expect(state.inferredRole?.role, LifeRole.student);
      expect(state.inferredContext?.context, LifeContext.studyTime);
      expect(state.sceneMode, 'personal');
      expect(state.sceneSwitchNotice, isNull);

      // 开启立即按当前数据/时间刷新一次（此时可以自动切换）。
      await state.setSceneAuto(true);
      expect(prefs.getBool('scene_auto'), isTrue);
      // 真实当前时间可能落在夜间（低置信不切），明确再按固定周一 10:30 刷新验证。
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'student');
    });

    test('setExplicitRole 影响推断：显式家庭角色晚间切到 family', () async {
      final state = AppState();
      state.sceneMode = 'student';
      state.currentMember = {'id': 'm1'};
      await state.setSceneAuto(false);
      await state.setExplicitRole('family');
      expect(state.explicitRole, 'family');
      expect(state.inferredRole?.role, LifeRole.family);
      expect(state.inferredRole?.explicit, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('explicit_role'), 'family');

      // 开启自动切换后固定周一 20:30：家庭角色晚间 → family 场景。
      state.sceneAuto = true;
      state.sceneMode = 'student';
      state.sceneSwitchNotice = null;
      await state.refreshSceneContext(now: _monday2030);
      expect(state.inferredRole?.role, LifeRole.family);
      expect(state.inferredContext?.context, LifeContext.familyTime);
      expect(state.sceneMode, 'family');
      expect(state.sceneSwitchNotice?.toScene, 'family');

      // 恢复自动推断。
      await state.setExplicitRole(null);
      expect(state.explicitRole, isEmpty);
      expect(prefs.getString('explicit_role'), '');
    });

    test('saveMemberSettings(nextSceneMode) 记录手动情境偏好，后续同情境直接采用不弹提示', () async {
      final state = _studentState(scene: 'student');
      // 先在自动关闭状态下推断出当前情境（study）。
      await state.setSceneAuto(false);
      await state.refreshSceneContext(now: _monday1030);
      expect(state.inferredContext?.context, LifeContext.studyTime);
      expect(state.sceneMode, 'student');

      // 用户手动切到 family：saveMemberSettings 记住 study → family。
      await state.saveMemberSettings(nextSceneMode: 'family');
      expect(state.sceneMode, 'family');
      expect(state.manualContextScenes['study'], 'family');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('scene_manual_contexts_v1'), contains('"study":"family"'));
      expect(prefs.getString('scene_mode'), 'family');

      // 回到学生数据 + 自动开启：同情境（study）采用手动偏好 family，不弹提示。
      state.sceneAuto = true;
      state.sceneMode = 'student';
      state.sceneSwitchNotice = null;
      await state.refreshSceneContext(now: _monday1030);
      expect(state.inferredContext?.context, LifeContext.studyTime);
      expect(state.sceneMode, 'family');
      expect(state.sceneSwitchNotice, isNull);
    });

    test('SharedPreferences 重启恢复：开关/显式角色/策略/手动偏好/提示', () async {
      SharedPreferences.setMockInitialValues({
        'scene_mode': 'student',
        'scene_auto': false,
        'explicit_role': 'family',
        'scene_auto_policy_v1':
            '{"minConfidence":0.6,"disabledContexts":["study"],"undoCounts":{"study":2}}',
        'scene_manual_contexts_v1': '{"work":"family"}',
        'scene_switch_notice_v1':
            '{"contextKey":"study","contextLabel":"学习时段","reason":"上午有课程安排","fromScene":"personal","toScene":"student"}',
      });
      final state = AppState();
      await state.init();

      expect(state.sceneMode, 'student');
      expect(state.sceneAuto, isFalse);
      expect(state.explicitRole, 'family');
      expect(state.scenePolicy.disabledContexts, contains('study'));
      expect(state.scenePolicy.undoCounts['study'], 2);
      expect(state.manualContextScenes['work'], 'family');
      expect(state.sceneSwitchNotice?.toScene, 'student');
      expect(state.sceneSwitchNotice?.fromScene, 'personal');
      // sceneAuto=false 时 init 内刷新不清旧提示、不改 sceneMode。
      expect(state.sceneSwitchNotice, isNotNull);
      // 推断结果已更新（显式家庭角色）。
      expect(state.inferredRole?.role, LifeRole.family);
    });
  });

  group('动态农历 / 节气 / 节假日接入', () {
    test('cnHolidaySetFor 合并动态节日与 2026 静态连休，2028+ 动态生效', () {
      final s2026 = AppState.cnHolidaySetFor(2026);
      expect(s2026, contains('2026-02-17')); // 动态春节
      expect(s2026, contains('2026-10-07')); // 旧静态表连休兜底
      final s2028 = AppState.cnHolidaySetFor(2028);
      expect(s2028, contains('2028-01-26')); // 2028 春节
      expect(s2028, contains('2028-10-03')); // 2028 中秋
      expect(AppState.cnHolidaysAround(DateTime(2028, 1, 1)), contains('2028-01-26'));
    });

    test('upcomingSolarTermHint / isTodayHoliday 在动态实现下可用', () async {
      expect(AppState.kSolarTerms, isNotEmpty, reason: '旧静态常量保留兼容');
      expect(st.upcomingSolarTermHint(DateTime(2026, 12, 21)), '距「冬至」还有 1 天（2026-12-22）');
      final state = AppState();
      expect(state.upcomingSolarTermHint, isNotEmpty);
      expect(
        state.upcomingSolarTermHint.contains('节气') ||
            state.upcomingSolarTermHint.startsWith('距「'),
        isTrue,
      );
      expect(state.isTodayHoliday, isA<bool>());
      // 动态节假日在 2028 中秋当天判定为节假日。
      expect(st.isCnHoliday(DateTime(2028, 10, 3)), isTrue);
    });
  });

  group('设置页与首页轻提示', () {
    testWidgets('外观与首页：自动切换开关与角色 chips 写入 state / prefs', (tester) async {
      tester.view.physicalSize = const Size(500, 4200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = AppState();
      state.apiKey = '';
      await tester.pumpWidget(
        MaterialApp(home: AppearanceHomeSettingsPage(state: state)),
      );
      await tester.pumpAndSettle();

      final autoSwitch = find.byKey(const ValueKey('scene_auto_switch'));
      expect(autoSwitch, findsOneWidget);
      expect(tester.widget<SwitchListTile>(autoSwitch).value, isTrue);
      await tester.ensureVisible(autoSwitch);
      await tester.tap(autoSwitch);
      await tester.pumpAndSettle();
      expect(state.sceneAuto, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('scene_auto'), isFalse);
      expect(tester.widget<SwitchListTile>(autoSwitch).value, isFalse);

      final familyChip = find.byKey(const ValueKey('scene_role_family'));
      expect(familyChip, findsOneWidget);
      await tester.ensureVisible(familyChip);
      await tester.tap(familyChip);
      await tester.pumpAndSettle();
      expect(state.explicitRole, 'family');
      expect(prefs.getString('explicit_role'), 'family');
      expect(find.byKey(const ValueKey('scene_role_auto')), findsOneWidget);
      expect(find.byKey(const ValueKey('scene_inference_summary')), findsOneWidget);
    });

    testWidgets('提醒与自动记账：低风险自动确认开关默认开启，关闭写入 memberSettings', (tester) async {
      tester.view.physicalSize = const Size(500, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final state = AppState();
      state.apiKey = '';
      state.memberSettings = <String, dynamic>{};
      await tester.pumpWidget(
        MaterialApp(home: ReminderAutorecordSettingsPage(state: state)),
      );
      await tester.pumpAndSettle();

      final sw = find.byKey(const ValueKey('auto_confirm_payments_switch'));
      expect(sw, findsOneWidget);
      await tester.ensureVisible(sw);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(sw).value, isTrue);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(state.memberSettings?['auto_confirm_payments'], isFalse);
      expect(state.autoConfirmPayments, isFalse);
      expect(tester.widget<SwitchListTile>(sw).value, isFalse);

      // 重新开启。
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(state.memberSettings?['auto_confirm_payments'], isTrue);
      expect(state.autoConfirmPayments, isTrue);
    });

    testWidgets('首页顶部场景切换轻提示：一行展示、撤销恢复、关闭清除', (tester) async {
      tester.view.physicalSize = const Size(1080, 2700);
      tester.view.devicePixelRatio = 3.0;
      tester.view.padding = const FakeViewPadding(top: 24 * 3);
      tester.view.viewPadding = const FakeViewPadding(top: 24 * 3);
      addTearDown(tester.view.reset);

      final state = _studentState(scene: 'personal');
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'student');
      expect(state.sceneSwitchNotice, isNotNull);

      await tester.pumpWidget(MaterialApp(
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
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final banner = find.byKey(const ValueKey('home_scene_switch_banner'));
      expect(banner, findsOneWidget);
      expect(tester.getRect(banner).height, lessThanOrEqualTo(44));
      expect(find.textContaining('已切到学习视图'), findsOneWidget);
      expect(find.byKey(const ValueKey('home_scene_switch_undo')), findsOneWidget);
      expect(find.byKey(const ValueKey('home_scene_switch_ok')), findsOneWidget);

      // 点撤销：恢复 personal，横幅消失。
      await tester.tap(find.byKey(const ValueKey('home_scene_switch_undo')));
      await tester.pumpAndSettle();
      expect(state.sceneMode, 'personal');
      expect(state.sceneSwitchNotice, isNull);
      expect(banner, findsNothing);

      // 再次自动切换后点关闭：sceneMode 保持自动切换结果，只清提示。
      await state.refreshSceneContext(now: _monday1030);
      expect(state.sceneMode, 'student');
      expect(state.sceneSwitchNotice, isNotNull);
      await tester.pumpAndSettle();
      expect(banner, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('home_scene_switch_ok')));
      await tester.pumpAndSettle();
      expect(state.sceneSwitchNotice, isNull);
      expect(state.sceneMode, 'student');
      expect(banner, findsNothing);
    });
  });
}
