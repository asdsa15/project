// v1.8 profile-slim：「我的（ProfilePage）」彻底瘦身回归测试。
//
// 覆盖方案 §2.5E 第 2 部分：
//  - 一级页只有 3 个区块（个人名片卡 + 4 行核心个人设置 + 3 行系统与数据），
//    单屏可看完；零内联表单、零业务工具入口、零长表单；
//  - 每一行都能进入对应二级页，并看到从原 ProfilePage 迁出的完整功能入口：
//    外观（主题色 / 深浅 / 字号 / 场景 / 首页偏好）、
//    家庭共享与隐私（共享开关、厨房开关）、
//    AI 助手与记忆（AI 设置 / Persona / 管理员 LLM 路由占位）、
//    提醒与自动记账（通知与使用权限、支付监听、分类规则）、
//    备份导出、连接与成员管理（URL / API Key 输入框、成员分管）、版本与同步诊断；
//  - 二级页返回后一级页摘要实时刷新；
//  - 窄屏 320 / 360 宽度下一级页与全部二级页无溢出。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/profile_page.dart';
import 'package:lifeos_app/pages/settings/settings_ui.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/kitchen_feature_flag.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _rootRowKeys = <String>[
  'profile_v18_appearance_row',
  'profile_v18_privacy_row',
  'profile_v18_ai_row',
  'profile_v18_reminder_row',
  'profile_v18_backup_row',
  'profile_v18_connection_row',
  'profile_v18_diagnostics_row',
];

void _useSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

AppState _memberState({String name = '阿澈', String role = 'member'}) {
  return AppState()
    ..apiKey = ''
    ..currentMember = {
      'id': role == 'admin' ? 'm-admin' : 'm-member',
      'name': name,
      'role': role,
    };
}

AppState _configuredState({String name = '小满', String role = 'member'}) {
  return AppState()
    ..serverUrl = 'http://127.0.0.1:9'
    ..apiKey = 'demo-key'
    ..currentMember = {
      'id': 'm-configured',
      'name': name,
      'role': role,
    };
}

Future<void> _pumpProfile(
  WidgetTester tester,
  AppState state, {
  KitchenFeatureFlag? kitchenFlag,
  VoidCallback? onOpenLlmAdmin,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: ProfilePage(
        state: state,
        kitchenFlag: kitchenFlag,
        onOpenLlmAdmin: onOpenLlmAdmin,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// 确保一级页入口行可见后点击进入二级页。
Future<void> _openRow(WidgetTester tester, String key) async {
  final row = find.byKey(ValueKey(key));
  await tester.ensureVisible(row);
  await tester.pumpAndSettle();
  await tester.tap(row);
  await tester.pumpAndSettle();
}

/// 系统返回键回到一级页。
Future<void> _back(WidgetTester tester) async {
  await tester.pageBack();
  await tester.pumpAndSettle();
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    160,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('我的页 v1.8 瘦身 · 一级页', () {
    testWidgets('一级页 5 个区块：名片卡 + 个人工具 + 家庭协作与计划 + 4 行核心设置 + 3 行系统与数据，零内联表单与业务工具',
        (tester) async {
      _useSurface(tester, const Size(400, 800));
      final state = _memberState();
      await _pumpProfile(tester, state);

      // AppBar 仍是「我的」。
      expect(find.text('我的'), findsOneWidget);

      // v2.3 H2：恰好 5 个卡片区块（名片 / 个人工具 / 家庭协作与计划 / 核心设置 / 系统与数据）。
      expect(find.byType(Card), findsNWidgets(5));
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_core_section')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_system_section')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_personal_tools_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_personal_tools_entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_family_plan_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_family_plan_entry')), findsOneWidget);
      expect(find.text('个人设置'), findsOneWidget);
      expect(find.text('系统与数据'), findsOneWidget);

      // 个人工具 1 行（v2.3 H2）+ 家庭协作与计划 1 行 + 核心个人设置 4 行 + 系统与数据 3 行 = 9 行，每行都是 SettingsRow。
      expect(find.byType(SettingsRow), findsNWidgets(9));
      const titles = <String>[
        '个人工具',
        '家庭协作与计划',
        '外观与首页',
        '家庭共享与隐私',
        'AI 助手与记忆',
        '提醒与自动记账',
        '数据备份与导出',
        '服务器连接与切换',
        '版本与同步诊断',
      ];
      for (final title in titles) {
        expect(find.text(title), findsOneWidget, reason: '一级页应有「$title」行');
      }
      for (final key in _rootRowKeys) {
        expect(find.byKey(ValueKey(key)), findsOneWidget, reason: '一级页应有 $key');
      }

      // 核心区 4 行在系统区 3 行之上。
      final coreY = tester.getTopLeft(find.byKey(const ValueKey('profile_v18_core_section'))).dy;
      final systemY = tester.getTopLeft(find.byKey(const ValueKey('profile_v18_system_section'))).dy;
      expect(coreY, lessThan(systemY));

      // 名片卡：昵称 + 家庭角色 + 在线/同步状态摘要。
      final card = find.byKey(const ValueKey('profile_v18_account_card'));
      expect(find.descendant(of: card, matching: find.text('阿澈')), findsOneWidget);
      expect(find.descendant(of: card, matching: find.text('家庭成员')), findsOneWidget);
      final status = tester.widget<Text>(
        find.byKey(const ValueKey('profile_v18_sync_status')),
      );
      expect(status.data, contains('未连接'));

      // 每行一句话摘要。
      expect(find.textContaining('字号 100%'), findsOneWidget);
      expect(find.textContaining('厨房显示 · 家庭共享开关与历史收回'), findsOneWidget);
      expect(find.textContaining('AI 人设、记忆与个人 Key'), findsOneWidget);
      expect(find.textContaining('通知与权限 · 支付监听 · 分类规则'), findsOneWidget);
      expect(find.textContaining('导出 JSON / 账单 CSV · 云端快照'), findsOneWidget);
      expect(find.textContaining('未连接 · 配置服务器地址与 API Key'), findsOneWidget);
      expect(find.textContaining('未连接'), findsWidgets);

      // 零内联表单 / 零开关 / 零长列表 / 零业务工具。
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(TextFormField), findsNothing);
      expect(find.byType(ListTile), findsNothing);
      expect(find.byType(Switch), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
      expect(find.byType(ChoiceChip), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);
      for (final gone in const [
        'AI 个人周报（仅本人可见）',
        'AI 助手设置',
        'AI 人设与记忆',
        '趋势与预算',
        '健康数据',
        '主题配色与场景模式',
        '首页与共享偏好',
        '本周视图',
        '显示厨房',
        '服务器接入配置',
        'Server Base URL',
        '个人 X-API-Key',
        '保存并测试连接',
        '粘贴邀请码',
        '管理员 · 成员与密钥分管',
        '分配新成员',
        '数据导出与备份',
        '检查更新',
        '恢复标准',
        '长辈大字模式',
      ]) {
        expect(find.text(gone), findsNothing, reason: '「$gone」不应再出现在一级页');
      }
      for (final goneKey in const [
        'profile_v17_home_card',
        'profile_home_prefs_entry',
        'profile_week_view_entry',
        'profile_persona_entry',
        'profile_health_entry',
        'profile_v17_tools_card',
        'profile_family_sharing_entry',
        'profile_kitchen_feature_switch',
        'profile_ai_settings_entry',
        'profile_auto_record_health_entry',
        'profile_payment_inbox_entry',
        'profile_txn_rules_entry',
      ]) {
        expect(find.byKey(ValueKey(goneKey)), findsNothing, reason: '$goneKey 已迁入二级页');
      }
    });

    testWidgets('360x640 单屏可看完（一级页无需滚动），点名片卡进入账号与成员管理', (tester) async {
      _useSurface(tester, const Size(360, 640));
      final state = _memberState();
      await _pumpProfile(tester, state);

      final bottom = tester
          .getBottomRight(find.byKey(const ValueKey('profile_v18_diagnostics_row')))
          .dy;
      expect(bottom, lessThanOrEqualTo(640), reason: '最后一行「版本与同步诊断」应在首屏内');
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byKey(const ValueKey('profile_v18_root_list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.maxScrollExtent, 0, reason: '一级页应单屏看完，无需滚动');

      await tester.tap(find.byKey(const ValueKey('profile_v18_account_card')));
      await tester.pumpAndSettle();
      expect(find.text('账号与家庭成员管理'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_server_url_field')), findsOneWidget);
      await _back(tester);
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
      expect(find.text('个人设置'), findsOneWidget);
    });

    testWidgets('状态摘要：已连接但非管理员时显示主机、版本与同步状态', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final state = _configuredState(name: '小满', role: 'member');
      await _pumpProfile(tester, state);

      final card = find.byKey(const ValueKey('profile_v18_account_card'));
      expect(find.descendant(of: card, matching: find.text('小满')), findsOneWidget);
      expect(find.descendant(of: card, matching: find.text('家庭成员')), findsOneWidget);
      final status = tester.widget<Text>(
        find.byKey(const ValueKey('profile_v18_sync_status')),
      );
      // 已连接且有 Key（未同步过 / 可能已失败）：状态必须是「在线」或待同步/待重试之一，而非未连接。
      expect(status.data, isNot(contains('未连接')));
      expect(find.text('已连接 127.0.0.1:9'), findsOneWidget);
      expect(find.textContaining('v'), findsWidgets);
      expect(find.textContaining('同步'), findsWidgets);
    });
  });

  group('我的页 v1.8 瘦身 · 核心个人设置二级页', () {
    testWidgets('外观与首页：复用首页偏好入口 + 主题色 / 深浅 / 字号 / 场景，修改后摘要实时刷新', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final state = _memberState();
      await _pumpProfile(tester, state);

      await _openRow(tester, 'profile_v18_appearance_row');
      expect(find.text('外观与首页'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v17_home_card')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_home_prefs_entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_week_view_entry')), findsOneWidget);
      expect(find.text('首页与共享偏好'), findsOneWidget);
      expect(find.text('本周视图'), findsOneWidget);

      // 深色模式迁移到二级页的开关。
      final darkSwitch = find.byKey(const ValueKey('profile_v18_dark_mode_switch'));
      expect(tester.widget<Switch>(darkSwitch).value, isFalse);
      await tester.ensureVisible(darkSwitch);
      await tester.pumpAndSettle();
      await tester.tap(darkSwitch);
      await tester.pumpAndSettle();
      expect(state.darkMode, isTrue);

      // 五个主题色 chip 都在，点琥珀橙。
      for (final key in const ['blue', 'indigo', 'amber', 'rose', 'slate']) {
        expect(find.byKey(ValueKey('profile_v18_theme_$key')), findsOneWidget);
      }
      expect(find.text('主题配色与场景模式'), findsOneWidget);
      final amber = find.byKey(const ValueKey('profile_v18_theme_amber'));
      await tester.ensureVisible(amber);
      await tester.pumpAndSettle();
      await tester.tap(amber);
      await tester.pumpAndSettle();
      expect(state.themeKey, 'amber');

      // 字号与场景模式 chip 都可点。
      await _reveal(tester, find.text('恢复标准'));
      for (final label in const ['小号', '标准', '大号', '特大']) {
        expect(find.widgetWithText(ChoiceChip, label), findsOneWidget);
      }
      final big = find.byKey(const ValueKey('profile_v18_font_1.15'));
      await tester.ensureVisible(big);
      await tester.pumpAndSettle();
      await tester.tap(big);
      await tester.pumpAndSettle();
      expect(state.fontScale, closeTo(1.15, 1e-9));

      // 返回一级页：外观摘要同步更新。
      await _back(tester);
      expect(find.text('外观与首页'), findsOneWidget);
      expect(find.textContaining('琥珀橙 · 深色 · 字号 115%'), findsOneWidget);
    });

    testWidgets('家庭共享与隐私：家庭共享入口 + 显示厨房开关；关闭后摘要变为「厨房隐藏」', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final store = MemoryKitchenFlagStore();
      final flag = KitchenFeatureFlag(store: store);
      addTearDown(flag.dispose);
      final state = _memberState();
      await _pumpProfile(tester, state, kitchenFlag: flag);

      await _openRow(tester, 'profile_v18_privacy_row');
      expect(find.text('家庭共享与隐私'), findsOneWidget);
      await _reveal(tester, find.byKey(const ValueKey('profile_kitchen_feature_switch')));
      expect(find.byKey(const ValueKey('profile_family_sharing_entry')), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('profile_family_sharing_entry')),
          matching: find.text('家庭共享'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('各模块的分享'), findsOneWidget);
      expect(find.text('显示厨房'), findsOneWidget);

      final switchFinder = find.byKey(const ValueKey('profile_kitchen_feature_switch'));
      expect(tester.widget<SwitchListTile>(switchFinder).value, isTrue);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(flag.enabled, isFalse);
      expect(store.value, isFalse);
      expect(find.textContaining('已隐藏厨房入口，厨房数据与库存不会被删除'), findsOneWidget);

      await _back(tester);
      expect(find.textContaining('厨房隐藏 · 家庭共享开关与历史收回'), findsOneWidget);

      // 再次进入并恢复显示。
      await _openRow(tester, 'profile_v18_privacy_row');
      await _reveal(tester, find.byKey(const ValueKey('profile_kitchen_feature_switch')));
      await tester.tap(find.byKey(const ValueKey('profile_kitchen_feature_switch')));
      await tester.pumpAndSettle();
      expect(flag.enabled, isTrue);
      await _back(tester);
      expect(find.textContaining('厨房显示 · 家庭共享开关与历史收回'), findsOneWidget);

      // 原「证件与敏感资料保险箱」入口（profile_sensitive_docs_entry）也迁入本页，仍可达。
      await _openRow(tester, 'profile_v18_privacy_row');
      final docsEntry = find.byKey(const ValueKey('profile_sensitive_docs_entry'));
      await _reveal(tester, docsEntry);
      expect(docsEntry, findsOneWidget);
      expect(find.text('证件与敏感资料保险箱'), findsOneWidget);
      await tester.tap(docsEntry);
      await tester.pumpAndSettle();
      expect(find.text('证件与保单'), findsOneWidget);
      await _back(tester);
      expect(find.text('家庭共享与隐私'), findsOneWidget);
      await _back(tester);
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
    });

    testWidgets('AI 助手与记忆：AI 设置 + Persona 入口保留；仅管理员可见 LLM 路由占位入口', (tester) async {
      _useSurface(tester, const Size(400, 800));

      // 普通成员：没有管理员路由占位。
      await _pumpProfile(tester, _memberState());
      await _openRow(tester, 'profile_v18_ai_row');
      expect(find.text('AI 助手与记忆'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_ai_settings_entry')), findsOneWidget);
      expect(find.text('AI 助手设置'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_persona_entry')), findsOneWidget);
      expect(find.text('AI 人设与记忆'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_llm_admin')), findsNothing);
      await _back(tester);
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);

      // 管理员：显示 LLM 路由占位入口；未接线回调时给出占位提示。
      final admin = _memberState(name: '管理员阿澈', role: 'admin');
      await _pumpProfile(tester, admin);
      expect(find.textContaining('管理员路由'), findsOneWidget);
      final card = find.byKey(const ValueKey('profile_v18_account_card'));
      expect(find.descendant(of: card, matching: find.text('管理员')), findsOneWidget);
      await _openRow(tester, 'profile_v18_ai_row');
      expect(find.byKey(const ValueKey('profile_persona_entry')), findsOneWidget);
      final llmAdmin = find.byKey(const ValueKey('profile_v18_llm_admin'));
      expect(llmAdmin, findsOneWidget);
      await _reveal(tester, llmAdmin);
      await tester.tap(llmAdmin);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.textContaining('管理员 LLM 路由面板即将开放'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // 管理员：宿主注入 onOpenLlmAdmin 回调后点击即调用（第二波 ai-app 接线点）。
      await _back(tester);
      var opened = 0;
      await _pumpProfile(tester, _memberState(name: '管理员阿澈', role: 'admin'),
          onOpenLlmAdmin: () => opened++);
      await _openRow(tester, 'profile_v18_ai_row');
      await _reveal(tester, find.byKey(const ValueKey('profile_v18_llm_admin')));
      await tester.tap(find.byKey(const ValueKey('profile_v18_llm_admin')));
      await tester.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('提醒与自动记账：权限状态、支付监听引导、收件箱、分类规则与日常提醒入口', (tester) async {
      _useSurface(tester, const Size(400, 800));
      await _pumpProfile(tester, _memberState());

      await _openRow(tester, 'profile_v18_reminder_row');
      expect(find.text('提醒与自动记账'), findsOneWidget);
      for (final pair in const {
        'profile_auto_record_health_entry': '自动记账健康',
        'profile_payment_inbox_entry': '支付事件收件箱',
        'profile_txn_rules_entry': '记账分类规则',
        'profile_reminder_schedule_entry': '日常提醒与静默时段',
      }.entries) {
        await _reveal(tester, find.byKey(ValueKey(pair.key)));
        expect(find.byKey(ValueKey(pair.key)), findsOneWidget, reason: '应保留 ${pair.key}');
        expect(find.text(pair.value), findsOneWidget, reason: '应显示「${pair.value}」');
      }
      expect(find.text('屏幕时长采集（使用情况访问）'), findsOneWidget);
      expect(find.text('微信/支付宝通知记账（本地解析）'), findsOneWidget);
      expect(find.textContaining('未授权'), findsWidgets);
      expect(find.textContaining('权限状态：通知使用权'), findsOneWidget);
      // 已连接成员才可配置提醒（本用例为未连接成员：入口置灰仍可见）。
      final reminders = tester.widget<ListTile>(
        find.byKey(const ValueKey('profile_reminder_schedule_entry')),
      );
      expect(reminders.onTap, isNotNull);

      await _back(tester);
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
    });
  });

  group('我的页 v1.8 瘦身 · 系统与数据二级页', () {
    testWidgets('数据备份与导出：JSON / 账单 CSV / 云端快照按钮', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final admin = _memberState(name: '管理员阿澈', role: 'admin');
      await _pumpProfile(tester, admin);

      // 一级页诊断摘要显示版本号。
      expect(find.textContaining('v'), findsWidgets);
      await _openRow(tester, 'profile_v18_backup_row');
      expect(find.text('数据备份与导出'), findsOneWidget);
      expect(find.text('数据导出与备份'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_export_json')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_export_csv')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_cloud_snapshot')), findsOneWidget);
      expect(find.text('导出 JSON'), findsOneWidget);
      expect(find.text('导出账单 CSV'), findsOneWidget);
      expect(find.text('立即云端快照'), findsOneWidget);
      expect(find.textContaining('尚未连接服务器'), findsOneWidget);
      await _back(tester);
      expect(find.text('系统与数据'), findsOneWidget);
    });

    testWidgets('服务器连接与切换（管理员）：URL / API Key 输入框、成员密钥分管与新增成员表单', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final admin = _memberState(name: '管理员阿澈', role: 'admin');
      await _pumpProfile(tester, admin);

      await _openRow(tester, 'profile_v18_connection_row');
      expect(find.text('账号与家庭成员管理'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_server_url_field')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_api_key_field')), findsOneWidget);
      expect(find.text('Server Base URL'), findsOneWidget);
      expect(find.text('个人 X-API-Key'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_paste_invite')), findsOneWidget);
      expect(find.text('粘贴邀请码'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_save_and_test')), findsOneWidget);
      expect(find.text('保存并测试连接'), findsOneWidget);
      expect(find.text('立即同步'), findsOneWidget);
      expect(find.text('重算目标/提醒'), findsOneWidget);
      // 未连接时没有「切换账号」，避免误清空本机配置。
      expect(find.byKey(const ValueKey('profile_v18_switch_account')), findsNothing);

      // 管理员 · 成员与密钥分管中心。
      final addBtn = find.byKey(const ValueKey('profile_v18_add_member_button'));
      await _reveal(tester, addBtn);
      expect(find.byKey(const ValueKey('profile_v18_members_card')), findsOneWidget);
      expect(find.text('管理员 · 成员与密钥分管'), findsOneWidget);
      expect(find.text('分配新成员'), findsOneWidget);
      expect(find.textContaining('暂无成员列表'), findsOneWidget);
      await tester.tap(addBtn);
      await tester.pumpAndSettle();
      expect(find.text('新增家庭成员'), findsOneWidget);
      expect(find.text('成员称呼（如 妈妈 / 伴侣）'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(find.text('新增家庭成员'), findsNothing);

      await _back(tester);
      expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
    });

    testWidgets('服务器连接与切换（已连接普通成员）：显示「切换账号」入口', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final state = _configuredState(name: '小满', role: 'member');
      await _pumpProfile(tester, state);

      await _openRow(tester, 'profile_v18_connection_row');
      expect(find.text('账号与家庭成员管理'), findsOneWidget);
      // 普通成员不显示管理员成员分管中心。
      expect(find.byKey(const ValueKey('profile_v18_members_card')), findsNothing);
      final switchBtn = find.byKey(const ValueKey('profile_v18_switch_account'));
      await _reveal(tester, switchBtn);
      expect(switchBtn, findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '切换账号'), findsOneWidget);
      // 输入框回显当前服务器地址。
      final urlField = tester.widget<TextField>(
        find.byKey(const ValueKey('profile_v18_server_url_field')),
      );
      expect(urlField.controller?.text, 'http://127.0.0.1:9');

      await _back(tester);
      expect(find.textContaining('已连接 127.0.0.1:9'), findsOneWidget);
    });

    testWidgets('版本与同步诊断：同步状态、立即同步 / 重算、当前版本与检查更新', (tester) async {
      _useSurface(tester, const Size(400, 800));
      final state = _configuredState(name: '小满', role: 'admin');
      await _pumpProfile(tester, state);

      expect(find.textContaining('v'), findsWidgets);
      await _openRow(tester, 'profile_v18_diagnostics_row');
      expect(find.text('版本与同步诊断'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_sync_headline')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_sync_now')), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_recalc_rules')), findsOneWidget);
      expect(find.text('立即同步'), findsOneWidget);
      expect(find.text('重算目标/提醒'), findsOneWidget);
      final versionTile = find.byKey(const ValueKey('profile_v18_version_tile'));
      await _reveal(tester, find.byKey(const ValueKey('profile_v18_check_update')));
      expect(versionTile, findsOneWidget);
      expect(find.text('当前安装版本'), findsOneWidget);
      expect(find.textContaining('App 内置版本'), findsOneWidget);
      expect(find.byKey(const ValueKey('profile_v18_check_update')), findsOneWidget);
      expect(find.text('检查更新'), findsOneWidget);
      await _back(tester);
      expect(find.text('服务器连接与切换'), findsOneWidget);
    });
  });

  group('我的页 v1.8 瘦身 · 窄屏无溢出', () {
    for (final width in const <double>[320, 360]) {
      testWidgets('宽 ${width.toInt()} x 640：一级页与全部二级页可滚动到底且无溢出', (tester) async {
        _useSurface(tester, Size(width, 640));
        final store = MemoryKitchenFlagStore();
        final flag = KitchenFeatureFlag(store: store);
        addTearDown(flag.dispose);
        final admin = _memberState(name: '阿澈', role: 'admin');
        await _pumpProfile(tester, admin, kitchenFlag: flag);
        expect(tester.takeException(), isNull);

        // 一级页：所有行可滚动触达（640px 高度懒构建 ListView，底行进入视口后可见 7–8 行）。
        await _reveal(tester, find.byKey(const ValueKey('profile_v18_diagnostics_row')));
        expect(find.byType(SettingsRow).evaluate().length, greaterThanOrEqualTo(7));
        expect(tester.takeException(), isNull);

        // 逐行进入二级页并滚动到底，验证无 RenderFlex overflow。
        for (final rowKey in _rootRowKeys) {
          await _openRow(tester, rowKey);
          expect(tester.takeException(), isNull, reason: '$rowKey 打开后不应溢出');
          for (var i = 0; i < 4; i++) {
            await tester.drag(
              find.byType(Scrollable).first,
              const Offset(0, -420),
              warnIfMissed: false,
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull, reason: '$rowKey 滚动后不应溢出');
          }
          await _back(tester);
          // v2.3：一级页是懒构建的 ListView；二级页返回后先滚回顶部，
          // 让名片卡重新进入视口（否则 640 高视口下它可能已被回收）。
          final rootScroll = tester.state<ScrollableState>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('profile_v18_root_list')),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          rootScroll.position.jumpTo(0);
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('profile_v18_account_card')), findsOneWidget);
        }
      });
    }
  });
}
